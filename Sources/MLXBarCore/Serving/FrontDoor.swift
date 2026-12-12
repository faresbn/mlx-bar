// SPDX-License-Identifier: Apache-2.0
//
// The front door (plan §5, M3): what AnythingLLM and curl talk to.
//
// - Two listeners on one port, 127.0.0.1 and [::1], because `localhost` can
//   resolve to either (R13; spikes/hummingbird-two-listeners). If either
//   address is taken, neither runs, and the error names it (R12).
// - Only real clients get in (R1): Host must be this Mac with the right
//   port; a browser's Origin header is refused unless allowed in Settings;
//   POST bodies must be JSON; no CORS headers are ever sent.
// - Bodies are capped at 64 MB (413 above); bad JSON or a missing model is
//   400; nothing a client sends can crash it (R16).
// - Errors before the answer starts are OpenAI-shaped HTTP errors. After
//   streaming has started, one `data: {"error": …}` event and a close,
//   without [DONE], which openai-node turns into an error (R15).
// - A client that leaves cancels its request upstream and gives up its
//   place in the queue: the connection's close is watched, since a write
//   alone notices too late (spike finding).
// - Logs hold models, sizes, timings and errors, never text (R9).

import Foundation
import Hummingbird
import NIOCore
import Synchronization

public struct FrontDoorContext: RequestContext {
    public var coreContext: CoreRequestContextStorage
    public let channel: any Channel

    public init(source: ApplicationRequestContextSource) {
        coreContext = .init(source: source)
        channel = source.channel
    }

    public var maxUploadSize: Int { FrontDoor.maxBody }
}

public final class FrontDoor: Sendable {
    public static let maxBody = 64 * 1024 * 1024

    private let core: ServingCore
    public let port: Int
    private let allowedOrigins: Set<String>
    private let log: RequestLog
    /// R15's two stall limits for a request body of this size. Tests shorten
    /// them.
    private let limits: @Sendable (Int) -> UpstreamCall.Limits

    public init(core: ServingCore, port: Int, allowedOrigins: [String] = [], log: RequestLog = RequestLog(),
                limits: @escaping @Sendable (Int) -> UpstreamCall.Limits = UpstreamCall.Limits.forPrompt(bytes:)) {
        self.core = core
        self.port = port
        self.allowedOrigins = Set(allowedOrigins.map { $0.lowercased() })
        self.log = log
        self.limits = limits
    }

    // MARK: Running

    /// Runs both listeners until cancelled. Throws, naming the address, if
    /// either can't bind.
    public func run() async throws {
        let v4 = Application(router: makeRouter(), configuration: .init(address: .hostname("127.0.0.1", port: port), serverName: nil))
        let v6 = Application(router: makeRouter(), configuration: .init(address: .hostname("::1", port: port), serverName: nil))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { do { try await v4.run() } catch { throw FrontDoorError.listener("127.0.0.1:\(self.port)", error) } }
            group.addTask { do { try await v6.run() } catch { throw FrontDoorError.listener("[::1]:\(self.port)", error) } }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    func makeRouter() -> Router<FrontDoorContext> {
        let router = Router(context: FrontDoorContext.self)
        router.add(middleware: GuardMiddleware(port: port, allowedOrigins: allowedOrigins))
        router.get("/v1/models") { _, _ in try await self.models() }
        router.get("/v1/models/status") { _, _ in try await self.modelStatus() }
        router.post("/v1/chat/completions") { request, context in try await self.chat(request, context) }
        router.post("/v1/embeddings") { request, context in try await self.embeddings(request, context) }
        // Everything else, any method.
        for method in [HTTPRequest.Method.get, .post, .put, .delete, .patch] {
            router.on("**", method: method) { _, _ in
                FrontDoor.error(404, "This route isn't available in this version of mlx-bar.", type: "not_found_error")
            }
        }
        return router
    }

    // MARK: GET /v1/models — shaped as oMLX's

    func models() async throws -> Response {
        let served = await core.catalog(includeEmbeddings: await core.listsEmbeddingModels)
        let data: [[String: Any]] = served.map {
            [
                "id": $0.id, "object": "model", "created": $0.created,
                "owned_by": $0.id.split(separator: "/").first.map(String.init) ?? "mlx-bar",
                "max_model_len": $0.contextCap,
            ]
        }
        return FrontDoor.json(200, ["object": "list", "data": data])
    }

    // MARK: GET /v1/models/status — AnythingLLM reads vision support here

    func modelStatus() async throws -> Response {
        let served = await core.catalog(includeEmbeddings: true)
        let models: [[String: Any]] = served.map {
            [
                "id": $0.id, "model_type": $0.category == .embedding ? "embedding" : ($0.vision ? "vlm" : "llm"),
                "thinking_default": $0.thinkingDefault.map { $0 as Any } ?? NSNull(),
                "max_model_len": $0.contextCap,
            ]
        }
        return FrontDoor.json(200, ["models": models])
    }

    // MARK: POST /v1/chat/completions

    func chat(_ request: Request, _ context: FrontDoorContext) async throws -> Response {
        var request = request
        let started = ContinuousClock.now
        let body: ByteBuffer
        do {
            body = try await request.collectBody(upTo: FrontDoor.maxBody)
        } catch {
            return FrontDoor.error(413, "The request is larger than 64 MB.", type: "invalid_request_error")
        }
        let bodyData = Data(buffer: body)
        guard let object = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
            return FrontDoor.error(400, "The request body isn't valid JSON.", type: "invalid_request_error")
        }
        guard let model = object["model"] as? String, !model.isEmpty else {
            return FrontDoor.error(400, "The request has no model.", type: "invalid_request_error")
        }
        guard object["messages"] is [Any] else {
            return FrontDoor.error(400, "The request has no messages.", type: "invalid_request_error")
        }
        let streaming = (object["stream"] as? Bool) ?? false

        // A client that leaves cancels everything from here on.
        let watch = ConnectionWatch(context.channel)

        if model == ServingCore.appleID, let apple = core.apple {
            return await appleChat(apple: apple, body: bodyData, watch: watch, channel: context.channel, started: started)
        }

        // Steps 1–3: registry, lease, gate. Cancelled if the client leaves.
        let session: EngineSession
        do {
            session = try await watch.run { try await self.core.acquire(modelID: model) }
        } catch let error as ServingError {
            log.write(model: model, bytes: bodyData.count, outcome: "refused \(error.httpStatus)", since: started)
            return FrontDoor.error(error.httpStatus, error.description, type: FrontDoor.errorType(error))
        } catch let error as LeaseError {
            // The engine stayed busy past the wait limit; the client is
            // still here, so it gets a 503 with the reason.
            log.write(model: model, bytes: bodyData.count, outcome: "refused 503 (queue wait)", since: started)
            return FrontDoor.error(503, error.description, type: "server_error")
        } catch {
            log.write(model: model, bytes: bodyData.count, outcome: "client left while waiting", since: started)
            return FrontDoor.error(499, "The client went away.", type: "cancelled")
        }

        // Step 4: relay. The lease is released exactly once, however this
        // ends: finished, failed, stalled or cancelled.
        let call = UpstreamCall(url: session.baseURL.appendingPathComponent("v1/chat/completions"),
                                body: FrontDoor.renamingModel(bodyData, to: session.engineModelID), apiKey: session.apiKey,
                                limits: limits(bodyData.count))
        // Owns the request until its response is written or thrown away. If
        // Hummingbird never runs the body (the header write failed), the
        // owner's deinit still releases the lease and cancels upstream.
        let releaser = Releaser(core: core, session: session, call: call, watch: watch)
        watch.onClose { [weak releaser] in releaser?.clientLeft() }

        let status: Int
        let contentType: String?
        do {
            let response = try await call.response()
            status = response.status
            contentType = response.contentType
        } catch {
            let stalled = (error as? UpstreamError)?.isStall ?? false
            releaser.release(stalled: stalled)
            log.write(model: model, bytes: bodyData.count, outcome: "engine failed", since: started)
            return FrontDoor.error(stalled ? 504 : 502, String(describing: error), type: "server_error")
        }

        // Not streaming, or the engine refused: collect, then answer with the
        // engine's own status and body.
        if !streaming || status != 200 {
            var collected = Data()
            do {
                for try await chunk in call.chunks { collected.append(chunk) }
            } catch {
                let stalled = (error as? UpstreamError)?.isStall ?? false
                releaser.release(stalled: stalled)
                return FrontDoor.error(stalled ? 504 : 502, String(describing: error), type: "server_error")
            }
            releaser.release(stalled: false)
            log.write(model: model, bytes: bodyData.count, outcome: "\(status), \(collected.count) bytes out", since: started)
            var headers = HTTPFields()
            headers[.contentType] = contentType ?? "application/json"
            return Response(status: .init(code: status), headers: headers,
                            body: .init(byteBuffer: ByteBuffer(bytes: collected)))
        }

        // Streaming: the status is sent now; errors from here on go in the
        // stream.
        let log = self.log
        let chunks = call.chunks
        var headers = HTTPFields()
        headers[.contentType] = contentType ?? "text/event-stream"
        headers[.cacheControl] = "no-cache"
        let channel = context.channel
        return Response(status: .ok, headers: headers, body: ResponseBody { writer in
            var bytesOut = 0
            var framer = SSEFramer()
            // A client that stays connected but stops reading would suspend
            // a write for ever while holding the lease. A write still
            // pending after 120 s closes the connection, which fails it.
            let writeWatch = WriteWatch(channel: channel, limit: .seconds(120))
            defer { writeWatch.stop() }
            do {
                for try await chunk in chunks {
                    // Only complete SSE frames go out, so an error event
                    // after them is always its own event.
                    let ready = framer.append(chunk)
                    guard !ready.isEmpty else { continue }
                    bytesOut += ready.count
                    try await writeWatch.during { try await writer.write(ByteBuffer(bytes: ready)) }
                }
                // URLSession reports an engine that drops the connection
                // mid-answer as a normal end. Without [DONE] it wasn't one.
                guard framer.endedWithDone else {
                    throw UpstreamError.failed("the engine closed the stream before the answer finished")
                }
                let rest = framer.remainder
                if !rest.isEmpty { try await writeWatch.during { try await writer.write(ByteBuffer(bytes: rest)) } }
                releaser.release(stalled: false)
                log.write(model: model, bytes: bodyData.count, outcome: "200 streamed, \(bytesOut) bytes out", since: started)
                try await writer.finish(nil)
            } catch {
                let stalled = (error as? UpstreamError)?.isStall ?? false
                if error is UpstreamError {
                    call.cancel()
                    releaser.release(stalled: stalled)
                } else {
                    releaser.clientLeft()
                }
                let why = stalled ? "engine stalled" : (error is UpstreamError ? "engine error" : "client left")
                log.write(model: model, bytes: bodyData.count, outcome: "stream ended early: \(why)", since: started)
                let event = FrontDoor.streamError(String(describing: error), type: stalled ? "timeout" : "server_error")
                try? await writer.write(ByteBuffer(bytes: event))
                try? await writer.finish(nil)
            }
        })
    }

    // MARK: POST /v1/embeddings (M5)

    /// AnythingLLM sends up to 500 inputs per request. The reply is passed
    /// through untouched: oMLX 0.7.3 encodes base64 itself, and a reply in
    /// plain numbers instead would corrupt AnythingLLM's document store
    /// without an error (research §9).
    static let maxEmbeddingInputs = 500

    func embeddings(_ request: Request, _ context: FrontDoorContext) async throws -> Response {
        var request = request
        let started = ContinuousClock.now
        let body: ByteBuffer
        do { body = try await request.collectBody(upTo: FrontDoor.maxBody) } catch {
            return FrontDoor.error(413, "The request is larger than 64 MB.", type: "invalid_request_error")
        }
        let bodyData = Data(buffer: body)
        guard let object = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] else {
            return FrontDoor.error(400, "The request body isn't valid JSON.", type: "invalid_request_error")
        }
        guard let model = object["model"] as? String, !model.isEmpty else {
            return FrontDoor.error(400, "The request has no model.", type: "invalid_request_error")
        }
        let count: Int
        switch object["input"] {
        case is String: count = 1
        case let list as [Any]: count = list.count
        default: return FrontDoor.error(400, "The request has no input.", type: "invalid_request_error")
        }
        guard count > 0, count <= FrontDoor.maxEmbeddingInputs else {
            return FrontDoor.error(400, "Send between 1 and \(FrontDoor.maxEmbeddingInputs) inputs per request.", type: "invalid_request_error")
        }

        // Checked before anything loads: a chat model named here would
        // otherwise be loaded (or swapped in) only to be refused.
        switch await core.category(of: model) {
        case nil:
            return FrontDoor.error(404, "There's no model called \(model) in mlx-bar.", type: "not_found_error")
        case .embedding?:
            break
        default:
            return FrontDoor.error(400, "\(model) isn't an embedding model.", type: "invalid_request_error")
        }

        let watch = ConnectionWatch(context.channel)
        let session: EngineSession
        do {
            session = try await watch.run { try await self.core.acquire(modelID: model) }
        } catch let error as ServingError {
            log.write(model: model, bytes: bodyData.count, outcome: "refused \(error.httpStatus)", since: started)
            return FrontDoor.error(error.httpStatus, error.description, type: FrontDoor.errorType(error))
        } catch let error as LeaseError {
            return FrontDoor.error(503, error.description, type: "server_error")
        } catch {
            log.write(model: model, bytes: bodyData.count, outcome: "client left while waiting", since: started)
            return FrontDoor.error(499, "The client went away.", type: "cancelled")
        }

        let call = UpstreamCall(url: session.baseURL.appendingPathComponent("v1/embeddings"),
                                body: FrontDoor.renamingModel(bodyData, to: session.engineModelID), apiKey: session.apiKey,
                                limits: limits(bodyData.count))
        let releaser = Releaser(core: core, session: session, call: call, watch: watch)
        watch.onClose { [weak releaser] in releaser?.clientLeft() }
        do {
            let response = try await call.response()
            var collected = Data()
            for try await chunk in call.chunks { collected.append(chunk) }
            releaser.release(stalled: false, embeddingInputs: count)
            log.write(model: model, bytes: bodyData.count, outcome: "\(response.status), \(count) inputs, \(collected.count) bytes out", since: started)
            // oMLX commits 200 after a grace period and can then send an
            // error object; openai-node would hand that back as a result. An
            // error envelope with no data becomes a non-success status;
            // successful bodies pass through byte for byte (M5 review).
            var status = response.status
            if status == 200, FrontDoor.isErrorEnvelope(collected) { status = 502 }
            var headers = HTTPFields()
            headers[.contentType] = response.contentType ?? "application/json"
            return Response(status: .init(code: status), headers: headers,
                            body: .init(byteBuffer: ByteBuffer(bytes: collected)))
        } catch {
            let stalled = (error as? UpstreamError)?.isStall ?? false
            releaser.release(stalled: stalled)
            return FrontDoor.error(stalled ? 504 : 502, String(describing: error), type: "server_error")
        }
    }

    /// OpenAI's error type for a refusal: a client's own mistake is an
    /// invalid request, not a server error (M5 review).
    static func errorType(_ error: ServingError) -> String {
        switch error.httpStatus {
        case 404: "not_found_error"
        case 400: "invalid_request_error"
        default: "server_error"
        }
    }

    /// A JSON body that's an error object and carries no `data`.
    static func isErrorEnvelope(_ body: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return false }
        return object["error"] != nil && object["data"] == nil
    }

    /// oMLX knows a model by its folder name, so its requests carry that
    /// name. Everything else in the body is passed on as sent.
    static func renamingModel(_ body: Data, to name: String?) -> Data {
        guard let name, var object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return body }
        object["model"] = name
        return (try? JSONSerialization.data(withJSONObject: object)) ?? body
    }

    // MARK: Apple's model (M4)

    /// Apple's lease and reservation, then the bridge. The bridge writes its
    /// own stream ending ([DONE], or one error event), so it's relayed as is.
    func appleChat(apple: AppleBridge, body: Data, watch: ConnectionWatch, channel: any Channel,
                   started: ContinuousClock.Instant) async -> Response {
        let model = ServingCore.appleID
        let core = self.core
        let token: UInt64
        do {
            token = try await watch.run { try await core.acquireApple() }
        } catch let error as ServingError {
            log.write(model: model, bytes: body.count, outcome: "refused \(error.httpStatus)", since: started)
            return FrontDoor.error(error.httpStatus, error.description, type: "server_error")
        } catch let error as LeaseError {
            return FrontDoor.error(503, error.description, type: "server_error")
        } catch {
            log.write(model: model, bytes: body.count, outcome: "client left while waiting", since: started)
            return FrontDoor.error(499, "The client went away.", type: "cancelled")
        }
        // Released once, however this ends; if the response is thrown away
        // unwritten, the owner's deinit releases (as Releaser does for optiq).
        let owner = AppleLeaseOwner(core: core, token: token, watch: watch)
        let release: @Sendable () -> Void = { owner.release() }

        // Run under the connection watch: a client that leaves cancels the
        // answer, and the lease is released only once it has ended, so a
        // second request can't run beside it (consultation 7).
        let response: AppleResponse
        do {
            response = try await watch.run { () async throws -> AppleResponse in try await apple.respond(to: body) }
        } catch {
            release()
            let error = (error as? AppleBridgeError) ?? AppleBridgeError.cancelled
            log.write(model: model, bytes: body.count, outcome: "refused \(error.status)", since: started)
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            if let retry = error.retryAfter { headers[.retryAfter] = String(retry) }
            return Response(status: .init(code: error.status), headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: error.body)))
        }

        switch response {
        case .complete(let data):
            release()
            log.write(model: model, bytes: body.count, outcome: "200, \(data.count) bytes out", since: started)
            var headers = HTTPFields()
            headers[.contentType] = "application/json"
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
        case .stream(let stream):
            let log = self.log
            var headers = HTTPFields()
            headers[.contentType] = "text/event-stream"
            headers[.cacheControl] = "no-cache"
            return Response(status: .ok, headers: headers, body: ResponseBody { writer in
                // A client that stops reading is cut off after 120 s, as on
                // optiq's path, so it can't hold Apple's lease.
                let writeWatch = WriteWatch(channel: channel, limit: .seconds(120))
                defer { writeWatch.stop(); release() }
                var bytesOut = 0
                do {
                    for try await chunk in stream {
                        bytesOut += chunk.count
                        try await writeWatch.during { try await writer.write(ByteBuffer(bytes: chunk)) }
                    }
                    log.write(model: model, bytes: body.count, outcome: "200 streamed, \(bytesOut) bytes out", since: started)
                } catch {
                    log.write(model: model, bytes: body.count, outcome: "stream ended early: client left", since: started)
                }
                try? await writer.finish(nil)
            })
        }
    }

    // MARK: Shapes

    static func json(_ status: Int, _ object: Any) -> Response {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        return Response(status: .init(code: status), headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    /// OpenAI's error shape.
    static func error(_ status: Int, _ message: String, type: String) -> Response {
        json(status, ["error": ["message": message, "type": type, "code": NSNull()]])
    }

    /// Whether a relayed SSE stream ended with its `data: [DONE]` event.
    static func endsWithDone(_ tail: Data) -> Bool {
        var framer = SSEFramer()
        _ = framer.append(tail)
        return framer.endedWithDone
    }

    /// One SSE error event; the stream then closes without [DONE].
    static func streamError(_ message: String, type: String) -> Data {
        let payload = (try? JSONSerialization.data(withJSONObject: ["error": ["message": message, "type": type]],
                                                   options: [.sortedKeys])) ?? Data()
        return Data("data: ".utf8) + payload + Data("\n\n".utf8)
    }
}

public enum FrontDoorError: Error, CustomStringConvertible {
    case listener(String, Error)

    public var description: String {
        switch self {
        case .listener(let address, let error):
            let text = String(describing: error)
            return text.contains("Address already in use")
                ? "Something else is already using \(address)."
                : "The front door couldn't listen on \(address): \(text)"
        }
    }

    public var address: String { switch self { case .listener(let a, _): a } }
}

// MARK: - R1 and R16 guards

struct GuardMiddleware: RouterMiddleware {
    typealias Context = FrontDoorContext
    let port: Int
    let allowedOrigins: Set<String>

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        let allowedHosts: Set<String> = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        guard let host = request.head.authority?.lowercased(), allowedHosts.contains(host) else {
            return FrontDoor.error(403, "mlx-bar only answers requests addressed to this Mac.", type: "forbidden")
        }
        if let origin = request.headers[.origin]?.lowercased(), !allowedOrigins.contains(origin) {
            return FrontDoor.error(403, "mlx-bar doesn't answer web pages. Allow this origin in Settings if you meant it to.", type: "forbidden")
        }
        if request.method == .post {
            let type = request.headers[.contentType]?.lowercased() ?? ""
            guard type.hasPrefix("application/json") else {
                return FrontDoor.error(415, "Requests must be application/json.", type: "invalid_request_error")
            }
        }
        var response: Response
        do {
            response = try await next(request, context)
        } catch let error as HTTPError where error.status == .notFound {
            // The router's own 404, for a path its trie can't place (it
            // doesn't backtrack to the "**" route from under /v1/).
            response = FrontDoor.error(404, "This route isn't available in this version of mlx-bar.", type: "not_found_error")
        }
        // Never any CORS headers.
        response.headers = HTTPFields(response.headers.filter { !$0.name.canonicalName.hasPrefix("access-control-") })
        return response
    }
}

// MARK: - Plumbing

/// Watches a client connection, so a request waiting with nothing to write
/// notices when the client leaves.
///
/// Hummingbird allows remote half-closure, so a client that closes its
/// socket shows up as `inputClosed`, not as the channel closing: the close
/// future alone fires only later, when the server closes too. A small
/// handler at the front of the pipeline catches `inputClosed` for the life
/// of this watch.
final class ConnectionWatch: Sendable {
    private let closed = Mutex<(done: Bool, handlers: [@Sendable () -> Void])>((false, []))
    private let channel: any Channel
    private let inputWatch: InputClosedHandler

    init(_ channel: any Channel) {
        self.channel = channel
        let inputWatch = InputClosedHandler()
        self.inputWatch = inputWatch
        inputWatch.onClosed = { [weak self] in self?.fire() }
        channel.closeFuture.whenComplete { [weak self] _ in self?.fire() }
        channel.pipeline.addHandler(inputWatch, position: .first).whenFailure { _ in }
    }

    deinit {
        channel.pipeline.removeHandler(inputWatch).whenFailure { _ in }
    }

    private func fire() {
        let handlers = closed.withLock { s -> [@Sendable () -> Void] in
            s.done = true
            defer { s.handlers = [] }
            return s.handlers
        }
        handlers.forEach { $0() }
    }

    func onClose(_ handler: @escaping @Sendable () -> Void) {
        let alreadyClosed = closed.withLock { s -> Bool in
            if !s.done { s.handlers.append(handler) }
            return s.done
        }
        if alreadyClosed { handler() }
    }

    /// Runs `work`, cancelling it if the client leaves first.
    func run<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task { try await work() }
        onClose { task.cancel() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Calls back when the client closes its side of the connection.
final class InputClosedHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = NIOAny
    private let callback = Mutex<(@Sendable () -> Void)?>(nil)

    var onClosed: (@Sendable () -> Void)? {
        get { callback.withLock { $0 } }
        set { callback.withLock { $0 = newValue } }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        context.fireChannelRead(data)
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let e = event as? ChannelEvent, e == .inputClosed { onClosed?() }
        context.fireUserInboundEventTriggered(event)
    }
}

/// Owns a relayed request: releases its session exactly once, and if it's
/// thrown away without that (a response body Hummingbird never ran), its
/// deinit releases and cancels upstream. Holding the watch keeps the
/// connection's close handler alive for as long as the request lives.
final class Releaser: Sendable {
    private let core: ServingCore
    private let session: EngineSession
    private let call: UpstreamCall?
    private let watch: ConnectionWatch?
    private let done = Mutex(false)

    init(core: ServingCore, session: EngineSession, call: UpstreamCall? = nil, watch: ConnectionWatch? = nil) {
        self.core = core
        self.session = session
        self.call = call
        self.watch = watch
    }

    deinit {
        if done.withLock({ !$0 }) {
            let core = self.core, session = self.session
            if session.engine == .omlx, let call {
                // oMLX keeps computing after its connection closes, so its
                // lease is held until the engine has finished (M5 review).
                Task {
                    await call.finished()
                    await core.release(session, engineStalled: call.stalled)
                }
            } else {
                call?.cancel()
                Task { await core.release(session, engineStalled: false) }
            }
        }
    }

    func release(stalled: Bool, embeddingInputs: Int? = nil) {
        let first = done.withLock { d -> Bool in
            defer { d = true }
            return !d
        }
        guard first else { return }
        let core = self.core, session = self.session
        Task { await core.release(session, engineStalled: stalled, embeddingInputs: embeddingInputs) }
    }

    /// The client left. optiq's request is cancelled at once (it runs one
    /// request at a time, so nothing can start before it stops). oMLX keeps
    /// computing after a disconnect, so its request is drained, bounded by
    /// the stall limits, before the lease is released (M5 review).
    func clientLeft() {
        guard let call else { release(stalled: false); return }
        if session.engine == .omlx {
            // Waited for, not read: the request's own handler may still be
            // iterating `chunks`, and a second reader traps (M5 tests).
            Task { [self] in
                await call.finished()
                // A stall that ended the drain still stops the engine
                // (consultation 7).
                self.release(stalled: call.stalled)
            }
        } else {
            call.cancel()
            release(stalled: false)
        }
    }
}

/// Holds Apple's lease for one request; released once, or by deinit.
final class AppleLeaseOwner: Sendable {
    private let core: ServingCore
    private let token: UInt64
    private let watch: ConnectionWatch
    private let done = Mutex(false)

    init(core: ServingCore, token: UInt64, watch: ConnectionWatch) {
        self.core = core
        self.token = token
        self.watch = watch
    }

    func release() {
        let first = done.withLock { d -> Bool in defer { d = true }; return !d }
        guard first else { return }
        let core = self.core, token = self.token
        Task { await core.releaseApple(token) }
    }

    deinit { release() }
}

/// Splits an SSE byte stream at event boundaries (a blank line), as
/// openai-node's decoder does, so only complete events are forwarded.
struct SSEFramer {
    private(set) var remainder = Data()
    private var lastEvent = Data()
    private static let boundary = Data("\n\n".utf8)

    /// Appends bytes; returns the complete events now ready to forward.
    mutating func append(_ chunk: Data) -> Data {
        remainder.append(chunk)
        guard let range = remainder.range(of: Self.boundary, options: .backwards) else { return Data() }
        let ready = remainder[..<range.upperBound]
        remainder = Data(remainder[range.upperBound...])
        // The last complete event in what's ready.
        let events = ready.dropLast(2)
        if let previous = events.range(of: Self.boundary, options: .backwards) {
            lastEvent = Data(events[previous.upperBound...])
        } else {
            lastEvent = Data(events)
        }
        return Data(ready)
    }

    /// The stream's final event was `data: [DONE]` (with or without a
    /// closing blank line).
    var endedWithDone: Bool {
        let trailing = String(decoding: remainder, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty { return trailing == "data: [DONE]" }
        return String(decoding: lastEvent, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "data: [DONE]"
    }
}

/// Closes a client connection whose write has been pending too long.
final class WriteWatch: Sendable {
    private let state = Mutex<(pendingSince: ContinuousClock.Instant?, stopped: Bool)>((nil, false))

    init(channel: any Channel, limit: Duration) {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                let overdue = self.state.withLock { s -> Bool? in
                    if s.stopped { return nil }
                    guard let since = s.pendingSince else { return false }
                    return ContinuousClock.now - since > limit
                }
                guard let overdue else { return }
                if overdue {
                    channel.close(promise: nil)
                    return
                }
            }
        }
    }

    func during<T>(_ write: () async throws -> T) async throws -> T {
        state.withLock { $0.pendingSince = .now }
        defer { state.withLock { $0.pendingSince = nil } }
        return try await write()
    }

    func stop() { state.withLock { $0.stopped = true } }
}

/// mlx-bar's request log: model, sizes, timings and outcome. Never a
/// prompt or an answer (R9). Capped and rotated.
public struct RequestLog: Sendable {
    public let url: URL

    public init(url: URL = AppPaths.logsDir.appendingPathComponent("requests.log")) { self.url = url }

    /// The model name comes from the client: no control characters or line
    /// breaks (so nothing can forge a log line), and at most `limit`
    /// characters (so it can't carry text into the log, R9).
    public static func clean(_ text: String, limit: Int = 120, joinSpaces: Bool = true) -> String {
        let scalars = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? "?" : Character($0) }
        let flat = joinSpaces ? String(scalars).replacingOccurrences(of: " ", with: "_") : String(scalars)
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    public func write(model: String, bytes: Int, outcome: String, since start: ContinuousClock.Instant) {
        let elapsed = ContinuousClock.now - start
        let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        let line = "\(ISO8601DateFormatter().string(from: Date())) model=\(RequestLog.clean(model)) in=\(bytes)B \(ms)ms \(RequestLog.clean(outcome, limit: 200, joinSpaces: false))\n"
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        LogFiles.rotateIfLarge(url, limitBytes: 4_000_000)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: url.path, contents: Data(line.utf8), attributes: [.posixPermissions: 0o600])
        }
    }
}
