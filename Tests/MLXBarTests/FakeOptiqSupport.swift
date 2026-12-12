// SPDX-License-Identifier: Apache-2.0
//
// The serving tests' world: a fake optiq (Tests/fixtures/serving/
// fake-optiq.py) installed in a throwaway engines folder, model folders whose
// names pick the fake's behaviour, a scripted asker, a front door on a free
// port, and small HTTP clients. Nothing here loads a real model or touches
// mlx-bar's real data folder (plan §11, R29).

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

enum ServingTestSupport {
    static var fixtures: URL {
        EngineTestSupport.packageRoot.appendingPathComponent("Tests/fixtures/serving", isDirectory: true)
    }

    /// A process's full command line, as `ps` shows it to any user.
    static func commandLine(of pid: Int32) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-ww", "-o", "command=", "-p", String(pid)]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A client that doesn't queue requests itself or time out while one
    /// waits its turn in mlx-bar.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 128
        c.timeoutIntervalForRequest = 300
        c.timeoutIntervalForResource = 600
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()

    static func waitFor(_ timeout: TimeInterval = 20, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return await condition()
    }

    /// A listening socket holding a port, as another app would. `port` 0
    /// takes any free one. Close the fd to let it go.
    static func holdPort(_ address: String, port: Int = 0) -> (fd: Int32, port: Int)? {
        let v6 = address.contains(":")
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var bound: Int32
        var got = 0
        if v6 {
            var one: Int32 = 1
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            inet_pton(AF_INET6, address, &addr.sin6_addr)
            var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
            bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
            _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            got = Int(UInt16(bigEndian: addr.sin6_port))
        } else {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr.s_addr = inet_addr(address)
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
            _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            got = Int(UInt16(bigEndian: addr.sin_port))
        }
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); return nil }
        return (fd, got)
    }

    // MARK: Raw HTTP, for headers URLSession won't let a test set (Host)

    struct RawResponse {
        let status: Int
        let head: String
        let body: String
    }

    /// One request over a plain socket. `address` is "127.0.0.1" or "::1".
    static func raw(_ address: String, port: Int, _ request: Data, timeout: Int = 15) -> RawResponse? {
        let v6 = address.contains(":")
        let fd = socket(v6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let connected: Int32
        if v6 {
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            inet_pton(AF_INET6, address, &addr.sin6_addr)
            connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr.s_addr = inet_addr(address)
            connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard connected == 0 else { return nil }
        // Written from another thread, so a server that answers before it
        // has read everything (413) is still heard.
        let writer = Thread {
            request.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = send(fd, buf.baseAddress! + off, min(buf.count - off, 1 << 20), 0)
                    if n <= 0 { return }
                    off += n
                }
            }
        }
        writer.start()
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if let text = String(data: data, encoding: .utf8), Self.complete(text) { break }
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let line = text.split(separator: "\r\n", maxSplits: 1).first,
              let status = Int(line.split(separator: " ").dropFirst().first ?? "") else { return nil }
        let parts = text.components(separatedBy: "\r\n\r\n")
        return RawResponse(status: status, head: parts.first ?? "", body: parts.dropFirst().joined(separator: "\r\n\r\n"))
    }

    /// A response with a Content-Length that has all arrived.
    private static func complete(_ text: String) -> Bool {
        guard let split = text.range(of: "\r\n\r\n") else { return false }
        let head = text[..<split.lowerBound].lowercased()
        guard let cl = head.split(separator: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
              let length = Int(cl.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) else { return false }
        return text[split.upperBound...].utf8.count >= length
    }
}

/// A value shared with @Sendable closures.
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

// MARK: - The scripted asker

/// Plays the panel and notification. Each question takes the next scripted
/// answer. Like the app's asker, a cancelled or withdrawn question is taken
/// down, and a click after that does nothing.
final class ScriptedAsker: LoadAsker, @unchecked Sendable {
    enum Step {
        case reply(LoadReply)
        case replyAfter(Duration, LoadReply)
        /// Waits for `answer` (a click), a withdrawal or cancellation.
        case wait
        /// Ignores cancellation and withdrawal, and answers after a delay:
        /// an asker that doesn't take the question down.
        case stubborn(Duration, LoadReply)
    }

    private let lock = NSLock()
    private var script: [Step]
    private let fallback: Step
    private var pending: [UUID: CheckedContinuation<LoadReply?, Never>] = [:]
    private var gone: Set<UUID> = []
    private(set) var questionsAsked: [LoadQuestion] = []
    private(set) var withdrawnIDs: [UUID] = []

    init(_ script: [Step] = [], otherwise: Step = .reply(LoadReply(.cancel))) {
        self.script = script
        self.fallback = otherwise
    }

    var questions: [LoadQuestion] { lock.lock(); defer { lock.unlock() }; return questionsAsked }
    var withdrawn: [UUID] { lock.lock(); defer { lock.unlock() }; return withdrawnIDs }
    var waiting: Int { lock.lock(); defer { lock.unlock() }; return pending.count }

    func ask(_ question: LoadQuestion) async -> LoadReply? {
        let step: Step = {
            lock.lock(); defer { lock.unlock() }
            questionsAsked.append(question)
            return script.isEmpty ? fallback : script.removeFirst()
        }()
        switch step {
        case .reply(let r):
            return r
        case .stubborn(let delay, let r):
            try? await Task.sleep(for: delay)   // cut short by cancellation, then...
            let start = ContinuousClock.now
            while ContinuousClock.now - start < delay { usleep(20_000) }   // ...ignores it
            return r
        case .replyAfter(let delay, let r):
            Task {
                try? await Task.sleep(for: delay)
                _ = self.answer(question.id, r)
            }
            return await held(question.id)
        case .wait:
            return await held(question.id)
        }
    }

    private func held(_ id: UUID) async -> LoadReply? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<LoadReply?, Never>) in
                lock.lock()
                if gone.contains(id) {
                    lock.unlock()
                    c.resume(returning: nil)
                } else {
                    pending[id] = c
                    lock.unlock()
                }
            }
        } onCancel: {
            _ = self.finish(id, nil)
        }
    }

    /// A click. False when the question is no longer up.
    @discardableResult
    func answer(_ id: UUID, _ reply: LoadReply) -> Bool { finish(id, reply) }

    func withdraw(_ id: UUID) async {
        lock.lock(); withdrawnIDs.append(id); lock.unlock()
        _ = finish(id, nil)
    }

    private func finish(_ id: UUID, _ reply: LoadReply?) -> Bool {
        lock.lock()
        let c = pending.removeValue(forKey: id)
        if c == nil, reply == nil { gone.insert(id) }
        lock.unlock()
        c?.resume(returning: reply)
        return c != nil
    }
}

// MARK: - The fake optiq world

/// A data folder with the fake optiq installed as engines/optiq/fake-0.8.2,
/// a model folder per test model, and logs and run/ inside it.
final class FakeOptiqWorld: @unchecked Sendable {
    let root: URL
    let layout: EngineLayout
    let logs: URL
    let runDir: URL
    let modelsDir: URL
    let key = EngineKey.generate()
    let supervisor: Supervisor

    init() throws {
        root = try EngineTestSupport.tempDir("serving")
        let data = root.appendingPathComponent("mlx bar data", isDirectory: true)
        layout = EngineLayout(enginesDir: data.appendingPathComponent("engines", isDirectory: true))
        logs = data.appendingPathComponent("logs", isDirectory: true)
        runDir = data.appendingPathComponent("run", isDirectory: true)
        modelsDir = root.appendingPathComponent("models", isDirectory: true)
        let fm = FileManager.default
        for d in [logs, modelsDir, layout.home(.optiq)] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try fm.createDirectory(at: runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let bin = layout.folder(.optiq, "fake-0.8.2").appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let exe = bin.appendingPathComponent("optiq")
        try fm.copyItem(at: ServingTestSupport.fixtures.appendingPathComponent("fake-optiq.py"), to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try layout.setCurrent(.optiq, folderName: "fake-0.8.2")
        supervisor = Supervisor(helperExecutable: EngineTestSupport.helperExecutable, runDir: runDir)
    }

    deinit {
        // Belt and braces: nothing a test started outlives it.
        for pid in EngineTestSupport.pids(matching: modelsDir.path) { kill(pid, SIGKILL) }
    }

    // MARK: Models

    /// Per token: 4 full-attention layers × 2 × 2 KV heads × 64 × 2 bytes.
    static let cachePerToken: Int64 = 4 * 2 * 2 * 64 * 2
    static let nativeContext = 8192

    /// A model folder. Its name starts with the fake's behaviour; `weightGB`
    /// is the weight file's apparent size (a sparse file, so no disk used).
    func model(_ behaviour: String = "normal", weightGB: Double = 1, params: [String: Any] = [:],
               vision: Bool = false, thinking: Bool? = nil) throws -> ServableModel {
        let name = "\(behaviour)-\(UUID().uuidString.prefix(8).lowercased())"
        let dir = modelsDir.appendingPathComponent("fake").appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let config: [String: Any] = [
            "model_type": "qwen3", "num_hidden_layers": 4, "num_attention_heads": 8, "num_key_value_heads": 2,
            "head_dim": 64, "max_position_embeddings": Self.nativeContext,
        ]
        try JSONSerialization.data(withJSONObject: config).write(to: dir.appendingPathComponent("config.json"))
        let weights = dir.appendingPathComponent("model.safetensors")
        fm.createFile(atPath: weights.path, contents: nil)
        let handle = try FileHandle(forWritingTo: weights)
        let bytes = Int64(weightGB * 1e9)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        try JSONSerialization.data(withJSONObject: params).write(to: dir.appendingPathComponent("fake.json"))
        if let thinking {
            try JSONSerialization.data(withJSONObject: ["enable_thinking": thinking])
                .write(to: dir.appendingPathComponent("generation_config.json"))
        }
        let facts = DiscoveredModel(
            id: "fake/\(name)", publisher: "fake", name: name, path: dir, weightsBytes: bytes,
            hasMTP: false, kvPlan: nil, moe: nil, hasVision: vision, audio: .absent, template: .none,
            isOptiQ: true,
            quant: QuantProfile(scalarBits: 4, targetBPW: nil, achievedBPW: nil, highBitLayers: nil, lowBitLayers: nil, baseModel: nil),
            attention: .unknown, modelType: "qwen3", nativeContext: Self.nativeContext)
        return ServableModel(id: facts.id, facts: facts, sizeBytes: bytes, vision: vision, canLoad: true,
                             loadBlockers: [], engine: .optiq, created: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// What the core reserves for a model at the full 8,192-token cap.
    static func reservation(weightGB: Double) -> Int64 {
        // The fake config's 8 query heads set what processing a prompt costs.
        MemoryMath.reservation(ModelMemorySpec(weightBytes: Int64(weightGB * 1e9), cacheBytesPerToken: cachePerToken,
                                               fixedCacheBytes: 0, nativeContext: nativeContext, attentionHeads: 8),
                               context: nativeContext)
    }

    // MARK: Engine and core

    func engine(startupLimit: Duration? = nil, choosePort: (@Sendable () -> Int?)? = nil) -> OptiqEngine {
        OptiqEngine(supervisor: supervisor, layout: layout, key: key, logsDir: logs,
                    startupLimit: startupLimit.map { limit in { _ in limit } } ?? OptiqEngine.startupLimit(sizeBytes:),
                    choosePort: choosePort ?? OptiqEngine.freePort)
    }

    static let gb: Int64 = 1_000_000_000

    /// A sample with this much to spare, by both figures.
    static func sample(spare: Int64, pressure: MemoryPressure = .normal) -> MemorySample {
        MemorySample(physical: 64 * gb, gpuWorkingSetLimit: 48 * gb, freeBytes: spare, purgeableBytes: 0,
                     fileCacheBytes: 0, compressedBytes: 0,
                     availablePercent: Int(min(100, spare * 100 / (64 * gb))), pressure: pressure, swapUsed: 0)
    }

    struct Core {
        let core: ServingCore
        let engine: OptiqEngine
        let asker: ScriptedAsker
        let spare: Box<Int64>
        let pressure: Box<MemoryPressure>
        let budget: Box<Int64>
        let models: Box<[ServableModel]>
    }

    func core(
        models: [ServableModel],
        asker: ScriptedAsker = ScriptedAsker(),
        engine: OptiqEngine? = nil,
        budgetGB: Double = 40,
        spareGB: Double = 40,
        askBeforeLoading: Bool = true,
        questionTimeout: Duration = .seconds(60)
    ) -> Core {
        let spare = Box(Int64(spareGB * 1e9))
        let pressure = Box(MemoryPressure.normal)
        let budget = Box(Int64(budgetGB * 1e9))
        let list = Box(models)
        let engine = engine ?? self.engine()
        let core = ServingCore(
            optiq: engine,
            settings: ServingSettings(askBeforeLoading: askBeforeLoading, idleUnloadMinutes: 0, reserveGB: 0, overrides: [:]),
            spareFigure: .strict,
            models: { list.value },
            asker: asker,
            sample: { FakeOptiqWorld.sample(spare: spare.value, pressure: pressure.value) },
            // The reserve setting comes off the budget, as on a real Mac.
            budget: { reserveGB in
                MemoryBudget(gpuWorkingSetLimit: budget.value, physicalMemory: 64 * FakeOptiqWorld.gb,
                             reserve: Int64(reserveGB * 1e9))
            },
            questionTimeout: questionTimeout)
        return Core(core: core, engine: engine, asker: asker, spare: spare, pressure: pressure, budget: budget, models: list)
    }

    // MARK: What the fake did

    var events: [String] {
        let text = (try? String(contentsOf: layout.home(.optiq).appendingPathComponent("events.log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    func events(_ kind: String, _ model: ServableModel? = nil) -> [String] {
        events.filter { $0.hasPrefix(kind + " ") && (model == nil || $0.contains(model!.facts.name)) }
    }

    /// The bytes of every answer the fake finished, oldest first.
    var sent: [Data] {
        let dir = layout.home(.optiq).appendingPathComponent("sent")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        let urls = names.map { dir.appendingPathComponent($0) }
        return urls.sorted {
            let a = (try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date) ?? .distantPast
            let b = (try? FileManager.default.attributesOfItem(atPath: $1.path)[.modificationDate] as? Date) ?? .distantPast
            return a < b
        }.compactMap { try? Data(contentsOf: $0) }
    }

    /// pids of fake optiq processes serving any of this world's models.
    var enginePIDs: [Int32] { EngineTestSupport.pids(matching: "optiq serve --model \(modelsDir.path)") }

    /// Every file under the data folder's logs, read as text.
    var logText: String {
        let fm = FileManager.default
        var out = ""
        if let e = fm.enumerator(at: logs, includingPropertiesForKeys: nil) {
            for case let url as URL in e { out += (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
        }
        return out
    }
}

// MARK: - A front door on a free port

final class RunningDoor: @unchecked Sendable {
    let door: FrontDoor
    let port: Int
    let task: Task<Void, Error>
    let log: RequestLog

    private init(door: FrontDoor, port: Int, task: Task<Void, Error>, log: RequestLog) {
        self.door = door
        self.port = port
        self.task = task
        self.log = log
    }

    var base: URL { URL(string: "http://127.0.0.1:\(port)")! }

    /// Starts on a port free on both addresses, retrying if [::1] turns out
    /// to be taken.
    static func start(_ core: ServingCore, logsDir: URL, allowedOrigins: [String] = [],
                      limits: (@Sendable (Int) -> UpstreamCall.Limits)? = nil) async throws -> RunningDoor {
        let log = RequestLog(url: logsDir.appendingPathComponent("requests.log"))
        for _ in 0..<8 {
            guard let port = OptiqEngine.freePort() else { continue }
            let door = FrontDoor(core: core, port: port, allowedOrigins: allowedOrigins, log: log,
                                 limits: limits ?? UpstreamCall.Limits.forPrompt(bytes:))
            let task = Task { try await door.run() }
            let running = RunningDoor(door: door, port: port, task: task, log: log)
            let up = await ServingTestSupport.waitFor(10) {
                if let r = ServingTestSupport.raw("::1", port: port,
                                                  Data("GET /v1/models/status HTTP/1.1\r\nHost: [::1]:\(port)\r\nConnection: close\r\n\r\n".utf8)),
                   r.status == 200,
                   let r4 = ServingTestSupport.raw("127.0.0.1", port: port,
                                                   Data("GET /v1/models/status HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n".utf8)),
                   r4.status == 200 { return true }
                return false
            }
            if up { return running }
            task.cancel()
            _ = await task.result
        }
        throw LiveTestFailure(description: "the front door didn't start on any free port")
    }

    func stop() async {
        task.cancel()
        _ = await task.result
    }

    // MARK: Requests

    static func chatBody(_ model: String, stream: Bool, text: String = "Say hello.") -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "model": model, "stream": stream,
            "messages": [["role": "user", "content": text]],
        ])
    }

    func request(_ path: String, method: String = "POST", body: Data? = nil,
                 contentType: String? = "application/json", headers: [String: String] = [:]) -> URLRequest {
        var r = URLRequest(url: base.appendingPathComponent(path))
        r.httpMethod = method
        r.httpBody = body
        if let contentType { r.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    func get(_ path: String) async throws -> (Int, Any?) {
        let (data, response) = try await ServingTestSupport.session.data(for: request(path, method: "GET", contentType: nil))
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, try? JSONSerialization.jsonObject(with: data))
    }

    struct Chat {
        let status: Int
        let body: Data
        var text: String { String(decoding: body, as: UTF8.self) }
        var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
        var errorMessage: String? { (json?["error"] as? [String: Any])?["message"] as? String }
        var hasDone: Bool { text.contains("data: [DONE]") }
        /// `data: {"error": …}` events in a stream.
        var streamErrors: [[String: Any]] {
            text.components(separatedBy: "\n\n").compactMap { event in
                guard event.hasPrefix("data: {") else { return nil }
                let obj = (try? JSONSerialization.jsonObject(with: Data(event.dropFirst(6).utf8))) as? [String: Any]
                return obj?["error"] as? [String: Any]
            }
        }
    }

    /// A chat request, read to the end. `onFirstByte` runs when the first
    /// body byte arrives.
    func chat(_ model: String, stream: Bool, text: String = "Say hello.",
              onFirstByte: (@Sendable () -> Void)? = nil) async throws -> Chat {
        let (bytes, response) = try await ServingTestSupport.session.bytes(for: request(
            "v1/chat/completions", body: Self.chatBody(model, stream: stream, text: text)))
        var body = Data()
        for try await b in bytes {
            if body.isEmpty { onFirstByte?() }
            body.append(b)
        }
        return Chat(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body)
    }
}
