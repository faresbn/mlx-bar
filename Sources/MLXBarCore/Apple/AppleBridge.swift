// SPDX-License-Identifier: Apache-2.0 AND MIT
//
// Apple's on-device model through mlx-bar's front door (plan §6, M4), built
// on apfel 1.17.1's libraries (§12, O2; spikes/apfel-engine/RESULT.md).
//
// - Availability, and whether the model supports the user's language, are
//   read at launch and before each request. Unavailable → 503 with Apple's
//   reason.
// - Each request gets a fresh apfel backend (`FoundationModelsBackend`, one
//   conversation): the system messages become its instructions, the earlier
//   turns its transcript, and the last user message is sent, with its
//   images when the model has vision.
// - The output limit is always set: 2,048 by default, because AnythingLLM
//   sends no `max_tokens`; a larger `max_tokens` is capped at what's left of
//   the context. The rebuilt transcript is counted with Apple's tokenizer
//   first, and an overflow is refused with 400 before anything is generated.
// - Streaming sends `chat.completion.chunk` deltas ending in [DONE]. The
//   answer's first delta arrives before the HTTP status is chosen, so an
//   error before it is an ordinary HTTP error; one after it is the in-stream
//   error event, without [DONE].
// - Usage is counted with Apple's tokenizer, in OpenAI's `usage` shape.
// - One request at a time is the front door's lease, not this file's.
//
// The backend is driven directly rather than through apfel's `OnDeviceEngine`
// so the raw error reaches the mapping: the engine's classifier folds
// `timeout` into `unknown`, and the table says 504. The snapshot-to-delta
// conversion in `generate` is adapted from apfel's
// `Sources/Engine/OnDeviceEngine.swift` (`send`), unchanged in substance.
// apfel is Copyright (c) 2026 Arthur Ficial / Franz Enzenhofer, MIT licence;
// the full notice is in NOTICE.

import ApfelCore
import ApfelEngine
import Foundation
import FoundationModels

// MARK: - What the bridge reports

public struct AppleAvailability: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case available
        /// Still downloading, including after an OS update.
        case downloading
        case notEligible
        case appleIntelligenceOff
        case unknown
    }

    public let status: Status
    /// Whether the model supports the Mac's language (`Locale.current`).
    public let supportsLanguage: Bool
    /// "AFM 3 Core Advanced" on this Mac; nil if the OS doesn't say.
    public let variant: String?
    public let vision: Bool

    public init(status: Status, supportsLanguage: Bool, variant: String? = nil, vision: Bool = false) {
        self.status = status
        self.supportsLanguage = supportsLanguage
        self.variant = variant
        self.vision = vision
    }

    public var isAvailable: Bool { status == .available }

    /// Whether first launch offers "Start now with Apple's model".
    public var canOfferStart: Bool { isAvailable && supportsLanguage }

    /// Apple's reason in a sentence, or nil when it's available.
    public var reason: String? {
        switch status {
        case .available: nil
        case .downloading: "Apple's model is still downloading. Try again later, or use a downloaded model."
        case .notEligible: "This Mac can't run Apple's model."
        case .appleIntelligenceOff: "Apple Intelligence is turned off. Turn it on in System Settings → Apple Intelligence & Siri."
        case .unknown: "Apple's model isn't available right now."
        }
    }

    init(_ info: EngineModelInfo, supportsLanguage: Bool) {
        let status: Status = switch info.availability {
        case .available: .available
        case .modelNotReady: .downloading
        case .deviceNotEligible: .notEligible
        case .appleIntelligenceNotEnabled: .appleIntelligenceOff
        case .unknownUnavailable: .unknown
        }
        self.init(status: status, supportsLanguage: supportsLanguage, variant: info.variantName,
                  vision: info.capabilities.names.contains(ModelCapability.vision.rawValue))
    }
}

public enum AppleResponse: Sendable {
    /// A whole `chat.completion`, for `stream` false or absent.
    case complete(Data)
    /// SSE bytes. It ends with `data: [DONE]`, or, after an error once the
    /// answer has started, with the bridge's in-stream error event and no
    /// [DONE]. It finishes without throwing either way: the bytes say how it
    /// ended. Stopping iteration cancels the answer.
    case stream(AsyncThrowingStream<Data, Error>)
}

// MARK: - The bridge

public struct AppleBridge: Sendable {
    /// Tokens kept for the answer when the client sends no `max_tokens`, and
    /// what `max_model_len` leaves out of the context.
    public static let outputReserve = 2048

    private let makeBackend: @Sendable () -> any GenerationBackend
    private let supportsLanguage: @Sendable () -> Bool

    /// Apple's model on this Mac.
    public init() {
        self.init(makeBackend: { FoundationModelsBackend() },
                  supportsLanguage: { SystemLanguageModel.default.supportsLocale(Locale.current) })
    }

    /// Tests pass a stub backend.
    init(makeBackend: @escaping @Sendable () -> any GenerationBackend,
         supportsLanguage: @escaping @Sendable () -> Bool = { true }) {
        self.makeBackend = makeBackend
        self.supportsLanguage = supportsLanguage
    }

    public func availability() async -> AppleAvailability {
        AppleAvailability(await makeBackend().modelInfo(), supportsLanguage: supportsLanguage())
    }

    /// The context size Apple reports, read now. Nil while the model is
    /// unavailable, and on a cold start before the runtime has reported a
    /// real size (apfel saw 0 for over a minute on macOS 27; its floor is a
    /// guess, so it isn't passed on).
    public func contextSize() async -> Int? {
        let backend = makeBackend()
        guard await backend.modelInfo().availability == .available else { return nil }
        let window = await backend.contextWindow()
        return window.isMeasured && window.tokens > 0 ? window.tokens : nil
    }

    /// What `/v1/models` reports: the context size less the answer's room.
    public func maxModelLen() async -> Int? {
        await contextSize().map { max(0, $0 - Self.outputReserve) }
    }

    /// Answers one `POST /v1/chat/completions` body.
    public func respond(to body: Data) async throws(AppleBridgeError) -> AppleResponse {
        let request = try Self.parse(body)
        let conversation = try AppleMessages.conversation(from: request.messages)

        let backend = makeBackend()
        let info = await backend.modelInfo()
        let availability = AppleAvailability(info, supportsLanguage: true)
        if let reason = availability.reason { throw .unavailable(reason) }

        var images: [PromptImage] = []
        if !conversation.imageURLs.isEmpty {
            guard availability.vision else { throw .noVision }
            guard conversation.imageURLs.count <= AppleMessages.maxImages else {
                throw .badRequest("At most \(AppleMessages.maxImages) images per request.")
            }
            for url in conversation.imageURLs { images.append(try AppleMessages.image(fromDataURL: url)) }
        }

        // The pre-check: Apple's tokenizer over exactly what will be sent.
        let promptTokens = await backend.count(entries: conversation.entries + [.prompt(conversation.prompt)])
        let window = await backend.contextWindow()
        let limit = try Self.outputLimit(requested: request.effectiveMaxTokens, promptTokens: promptTokens,
                                         window: window.isMeasured ? window.tokens : nil)

        var options = EngineOptions.defaults
        options.maxResponseTokens = limit
        options.temperature = request.temperature
        await backend.apply(options: options.normalized())
        await backend.reset(entries: conversation.entries)

        let events = Self.generate(backend: backend, prompt: conversation.prompt, images: images,
                                   promptTokens: promptTokens, limit: limit)
        let wire = AppleWire(model: request.model)
        if request.stream == true {
            return try await Self.stream(events, wire: wire, includeUsage: request.stream_options?.include_usage == true)
        }
        return try await Self.collect(events, wire: wire)
    }

    // MARK: Steps

    static func parse(_ body: Data) throws(AppleBridgeError) -> ChatCompletionRequest {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            throw .badRequest("The request body isn't valid JSON.")
        }
        // Any non-empty `tools`, before decoding, so a tool shape apfel's
        // types don't know still gets the plain answer. The handoff is M6.
        if let tools = object["tools"], !(tools is NSNull), (tools as? [Any])?.isEmpty != true {
            throw .tools
        }
        let request: ChatCompletionRequest
        do {
            request = try JSONDecoder().decode(ChatCompletionRequest.self, from: body)
        } catch {
            throw .badRequest("The request isn't a chat completion request mlx-bar can read: \(error.localizedDescription)")
        }
        if let max = request.effectiveMaxTokens, max < 1 {
            throw .badRequest("max_tokens must be at least 1.")
        }
        return request
    }

    /// The output limit. `window` is nil when Apple hasn't reported a real
    /// context size yet; the runtime's own overflow error then decides.
    static func outputLimit(requested: Int?, promptTokens: Int, window: Int?) throws(AppleBridgeError) -> Int {
        let wanted = requested ?? outputReserve
        guard let window else { return wanted }
        let left = window - promptTokens
        guard left > 0 else {
            throw .contextExceeded(tokens: promptTokens, limit: window)
        }
        if let requested, requested > left { return left }
        guard promptTokens + wanted <= window else {
            throw .contextExceeded(tokens: promptTokens, limit: window, answerRoom: wanted)
        }
        return wanted
    }

    enum Event: Sendable {
        case delta(String)
        case finished(FinishReason, TokenUsage)
        case failed(AppleBridgeError)
    }

    /// Runs one answer. Ends with `.finished` or `.failed`, unless it's
    /// cancelled, when it just ends. Dropping the stream cancels the answer.
    static func generate(backend: any GenerationBackend, prompt: String, images: [PromptImage],
                         promptTokens: Int, limit: Int) -> AsyncStream<Event> {
        AsyncStream { continuation in
            let task = Task {
                var text = ""
                var finish = FinishReason.stop
                do {
                    var previous = ""
                    for try await snapshot in await backend.stream(prompt: prompt, images: images) {
                        // Snapshots are cumulative; send only the new suffix,
                        // compared in Unicode scalars so a snapshot boundary
                        // inside a grapheme loses or repeats nothing.
                        let delta: String
                        if snapshot.unicodeScalars.starts(with: previous.unicodeScalars) {
                            delta = String(String.UnicodeScalarView(snapshot.unicodeScalars.dropFirst(previous.unicodeScalars.count)))
                        } else {
                            // A snapshot that rewrote earlier text (not seen in
                            // practice): send it whole.
                            delta = snapshot
                        }
                        if !delta.isEmpty {
                            text += delta
                            continuation.yield(.delta(delta))
                        }
                        previous = snapshot
                    }
                    try Task.checkCancellation()
                } catch {
                    let mapped = AppleErrorMap.map(error)
                    if mapped == .cancelled {
                        continuation.finish()
                        return
                    }
                    // Running out of context after some text is the model
                    // stopping at the limit, not a failure (apfel's
                    // StreamErrorResolver).
                    guard mapped.isContextExceeded, !text.isEmpty else {
                        continuation.yield(.failed(mapped))
                        continuation.finish()
                        return
                    }
                    finish = .length
                }
                let completionTokens = await backend.count(text: text)
                if finish == .stop {
                    finish = FinishReasonResolver.resolve(hasToolCalls: false, completionTokens: completionTokens, maxTokens: limit)
                }
                continuation.yield(.finished(finish, TokenUsage(promptTokens: promptTokens, completionTokens: completionTokens)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// A whole answer.
    static func collect(_ events: AsyncStream<Event>, wire: AppleWire) async throws(AppleBridgeError) -> AppleResponse {
        var text = ""
        for await event in events {
            switch event {
            case .delta(let delta): text += delta
            case .finished(let finish, let usage): return .complete(wire.completion(text: text, finish: finish, usage: usage))
            case .failed(let error): throw error
            }
        }
        throw .cancelled
    }

    private enum Start: Sendable {
        case started
        case failed(AppleBridgeError)
    }

    /// A streamed answer, returned once its first delta (or its error, or an
    /// empty answer's end) is in.
    static func stream(_ events: AsyncStream<Event>, wire: AppleWire, includeUsage: Bool) async throws(AppleBridgeError) -> AppleResponse {
        let (bytes, out) = AsyncThrowingStream<Data, Error>.makeStream()
        let (start, started) = AsyncStream<Start>.makeStream()
        let task = Task {
            var begun = false
            func begin(_ first: String) {
                out.yield(wire.firstChunk(first))
                begun = true
                started.yield(.started)
                started.finish()
            }
            for await event in events {
                switch event {
                case .delta(let delta):
                    if begun { out.yield(wire.deltaChunk(delta)) } else { begin(delta) }
                case .finished(let finish, let usage):
                    if !begun { begin("") }
                    out.yield(wire.finishChunk(finish))
                    if includeUsage { out.yield(wire.usageChunk(usage)) }
                    out.yield(AppleWire.done)
                case .failed(let error):
                    if begun { out.yield(error.streamEvent) } else { started.yield(.failed(error)) }
                }
            }
            started.finish()
            out.finish()
        }
        out.onTermination = { _ in task.cancel() }

        var first: Start?
        await withTaskCancellationHandler {
            for await s in start { first = s; break }
        } onCancel: {
            task.cancel()
        }
        switch first {
        case .started: return .stream(bytes)
        case .failed(let error): throw error
        case nil:
            task.cancel()
            throw .cancelled
        }
    }
}
