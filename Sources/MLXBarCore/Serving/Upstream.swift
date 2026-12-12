// SPDX-License-Identifier: Apache-2.0
//
// One request to an engine, relayed chunk by chunk as the engine sends it.
//
// URLSession's data delegate hands over bytes in the chunks they arrive in,
// so the front door can pass them on unchanged (byte for byte) and know the
// moment data stops. A watchdog cancels the call when the engine stalls
// (plan §11, R15):
//   - before the first data: 60 s plus 5 s per 1,000 prompt tokens
//   - after it: 120 s with no data

import Foundation
import Synchronization

public struct UpstreamResponse: Sendable, Equatable {
    public let status: Int
    public let contentType: String?
}

public enum UpstreamError: Error, Equatable, CustomStringConvertible {
    case stalledBeforeFirstToken(seconds: Int)
    case stalled(seconds: Int)
    case failed(String)

    public var description: String {
        switch self {
        case .stalledBeforeFirstToken(let s): "The engine sent nothing for \(s) seconds after the request."
        case .stalled(let s): "The engine stopped sending for \(s) seconds mid-answer."
        case .failed(let why): "The engine connection failed: \(why)"
        }
    }

    public var isStall: Bool {
        switch self {
        case .stalled, .stalledBeforeFirstToken: true
        case .failed: false
        }
    }
}

public final class UpstreamCall: NSObject, URLSessionDataDelegate, Sendable {
    public struct Limits: Sendable {
        public var firstData: Duration
        public var betweenData: Duration
        public init(firstData: Duration, betweenData: Duration) {
            self.firstData = firstData
            self.betweenData = betweenData
        }

        /// R15, from the request's size: about 4 bytes per prompt token.
        public static func forPrompt(bytes: Int) -> Limits {
            let tokens = bytes / 4
            return Limits(firstData: .seconds(60 + 5 * tokens / 1_000), betweenData: .seconds(120))
        }
    }

    private struct State {
        var task: URLSessionDataTask?
        var session: URLSession?
        var sawData = false
        var isEventStream = false
        var lines = KeepAliveLines()
        var lastActivity = ContinuousClock.now
        var stall: UpstreamError?
        var finished = false
        var response: Result<UpstreamResponse, Error>?
        var responseWaiters: [CheckedContinuation<UpstreamResponse, Error>] = []
        var completed = false
        var completionWaiters: [CheckedContinuation<Void, Never>] = []
    }

    /// The body, chunk by chunk, as the engine sends it.
    public let chunks: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let state = Mutex(State())
    private let limits: Limits

    public init(url: URL, body: Data, apiKey: String, limits: Limits) {
        (chunks, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        self.limits = limits
        super.init()

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 24 * 3600   // the watchdog decides
        config.timeoutIntervalForResource = 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let task = session.dataTask(with: request)
        state.withLock { $0.task = task; $0.session = session; $0.lastActivity = .now }

        continuation.onTermination = { [weak self] _ in self?.cancel() }
        task.resume()
        startWatchdog()
    }

    /// The engine's status line and content type, once they arrive.
    public func response() async throws -> UpstreamResponse {
        try await withCheckedThrowingContinuation { cont in
            let ready = state.withLock { s -> Result<UpstreamResponse, Error>? in
                if let r = s.response { return r }
                s.responseWaiters.append(cont)
                return nil
            }
            if let ready { cont.resume(with: ready) }
        }
    }

    private func settleResponse(_ result: Result<UpstreamResponse, Error>) {
        let waiters = state.withLock { s -> [CheckedContinuation<UpstreamResponse, Error>] in
            guard s.response == nil else { return [] }
            s.response = result
            defer { s.responseWaiters = [] }
            return s.responseWaiters
        }
        waiters.forEach { $0.resume(with: result) }
    }

    /// Returns once the engine's request has ended (finished, failed, or
    /// cancelled by a stall), without reading its body, so it can be awaited
    /// while something else iterates `chunks`: an AsyncThrowingStream allows
    /// only one task to iterate it at a time.
    public func finished() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = state.withLock { s -> Bool in
                if s.completed { return true }
                s.completionWaiters.append(cont)
                return false
            }
            if done { cont.resume() }
        }
    }

    private func complete() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.completed else { return [] }
            s.completed = true
            defer { s.completionWaiters = [] }
            return s.completionWaiters
        }
        waiters.forEach { $0.resume() }
    }

    /// Whether the stall watch ended this call. Read after `finished()`, so a
    /// release made on the client's behalf still reports a stalled engine.
    public var stalled: Bool { state.withLock { $0.stall != nil } }

    /// Where the byte stream is, line by line, across chunks: a keep-alive
    /// can arrive split over two chunks (peer re-check).
    struct KeepAliveLines: Sendable {
        var atLineStart = true
        var inComment = false

        /// Whether `data` carries any of the answer: anything but whitespace
        /// (oMLX's keep-alive while a non-streaming answer is computed) and,
        /// in an event stream, SSE comment lines (its streaming keep-alive in
        /// the "comment" mode mlx-bar sets). Keep-alives are relayed, but
        /// don't count as the engine making progress, so a stalled engine
        /// can't hide behind them (R15, consultation 7).
        mutating func carriesAnswer(_ data: Data, eventStream: Bool) -> Bool {
            var answer = false
            for byte in data {
                switch byte {
                case 0x0a:
                    atLineStart = true
                    inComment = false
                case 0x20, 0x0d, 0x09:
                    continue
                default:
                    if inComment { continue }
                    if atLineStart, eventStream, byte == UInt8(ascii: ":") {
                        inComment = true
                    } else {
                        answer = true
                    }
                    atLineStart = false
                }
            }
            return answer
        }
    }

    /// One chunk on its own (tests).
    static func isKeepAlive(_ data: Data, eventStream: Bool) -> Bool {
        var lines = KeepAliveLines()
        return !lines.carriesAnswer(data, eventStream: eventStream)
    }

    /// Cancels the engine request (the client left, or a stall).
    public func cancel() {
        let (task, session) = state.withLock { s -> (URLSessionDataTask?, URLSession?) in
            (s.task, s.session)
        }
        task?.cancel()
        session?.invalidateAndCancel()
    }

    private func startWatchdog() {
        let limits = self.limits
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                let verdict: UpstreamError? = self.state.withLock { s in
                    if s.finished { return nil }
                    let quiet = ContinuousClock.now - s.lastActivity
                    if !s.sawData, quiet > limits.firstData {
                        s.stall = .stalledBeforeFirstToken(seconds: Int(limits.firstData.components.seconds))
                    } else if s.sawData, quiet > limits.betweenData {
                        s.stall = .stalled(seconds: Int(limits.betweenData.components.seconds))
                    }
                    return s.stall
                }
                let done = self.state.withLock { $0.finished }
                if done { return }
                if let verdict {
                    self.state.withLock { $0.finished = true }
                    self.settleResponse(.failure(verdict))
                    self.continuation.finish(throwing: verdict)
                    self.cancel()
                    self.complete()
                    return
                }
            }
        }
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let type = http?.value(forHTTPHeaderField: "Content-Type") ?? ""
        state.withLock { $0.lastActivity = .now; $0.isEventStream = type.contains("text/event-stream") }
        settleResponse(.success(UpstreamResponse(status: http?.statusCode ?? 502,
                                                 contentType: http?.value(forHTTPHeaderField: "Content-Type"))))
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.withLock { s in
            guard s.lines.carriesAnswer(data, eventStream: s.isEventStream) else { return }
            s.lastActivity = .now
            s.sawData = true
        }
        continuation.yield(data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let stall = state.withLock { s -> UpstreamError? in
            let already = s.finished
            s.finished = true
            return already ? s.stall ?? UpstreamError.failed("cancelled") : nil
        }
        session.finishTasksAndInvalidate()
        defer { complete() }
        if stall != nil { return }   // the watchdog already finished the stream
        if let error {
            let failure = UpstreamError.failed(error.localizedDescription)
            settleResponse(.failure(failure))
            continuation.finish(throwing: failure)
        } else {
            settleResponse(.failure(UpstreamError.failed("the engine closed the connection without answering")))
            continuation.finish()
        }
    }
}
