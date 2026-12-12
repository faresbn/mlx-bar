// SPDX-License-Identifier: Apache-2.0
//
// oMLX under mlx-bar (plan §7, M5; research §4; notes/engines-2026-11.md).
//
// One `omlx serve` process holding several models, run under the
// supervising helper like optiq, so a quit or crash of mlx-bar stops it.
//
// Configured by environment variables only, because command-line flags get
// written into its settings (all read in oMLX 0.7.3's settings.py):
//   OMLX_BASE_PATH   its settings, logs and cache, inside mlx-bar's folder;
//                    it never reads ~/.omlx
//   OMLX_HOST/PORT   127.0.0.1 and a private port chosen free at each start
//   OMLX_API_KEY     the per-launch key; once set, a missing or wrong key
//                    gets 401 even on loopback (server.py:393–414), admin
//                    routes included (admin/auth.py: the main key as Bearer)
//   OMLX_MODEL_DIR   every connected source, comma-separated, always with
//                    mlx-bar's own models/; never the Hugging Face cache
//   OMLX_HF_CACHE_ENABLED + HF_HUB_CACHE  the cache, only through oMLX's
//                    own switch (settings.py:1509–1546, R25)
//   OMLX_SSD_CACHE_MAX_SIZE  capped at 4 GB (its default "auto" can grow to
//                    half the free disk)
//   HOME             oMLX's own folder: it writes a cluster script to
//                    ~/.omlx/bin at every start, ignoring OMLX_BASE_PATH
//
// Pins live in `model_settings.json` in its base path. mlx-bar clears every
// pin there while oMLX is stopped, so nothing reloads by itself at start
// (`preload_pinned_models()`), and pins each model itself before loading it.
//
// Callers hold oMLX's lease around every call here.

import Darwin
import Foundation

public enum OmlxEngineError: Error, Equatable, CustomStringConvertible {
    case notInstalled
    case failedToStart(String)
    case neverHealthy(seconds: Int, lastLines: String)
    case admin(String)
    case foldersMismatch(String)

    public var description: String {
        switch self {
        case .notInstalled: "oMLX isn't installed. Install it in Settings → Engines."
        case .failedToStart(let why): "oMLX didn't start: \(why)"
        case .neverHealthy(let s, let lines): "oMLX didn't become ready within \(s) seconds.\n\(lines)"
        case .admin(let why): "oMLX refused: \(why)"
        case .foldersMismatch(let why): "oMLX is reading folders mlx-bar didn't give it: \(why)"
        }
    }
}

/// One model as oMLX's `/v1/models/status` reports it.
public struct OmlxModelStatus: Sendable, Equatable {
    public let id: String
    public let loaded: Bool
    public let loading: Bool
    public let pinned: Bool
    public let modelPath: String?
    public let sourcePath: String?
    public let maxContextWindow: Int?
    public let modelType: String?
}

/// How oMLX is started: the folders it may read.
public struct OmlxFolders: Sendable, Equatable {
    public var modelDirs: [URL]
    /// A connected Hugging Face cache, or nil (then oMLX's own switch is off).
    public var hfCache: URL?

    public init(modelDirs: [URL], hfCache: URL?) {
        self.modelDirs = modelDirs
        self.hfCache = hfCache
    }
}

public actor OmlxEngine {
    public static let ssdCacheMax = "4GB"

    private let supervisor: Supervisor
    private let layout: EngineLayout
    private let key: EngineKey
    private let logsDir: URL
    private let startupLimit: Duration

    private var process: SupervisedProcess?
    private var port: Int?
    private var recentLines: [String] = []
    private var expectingExit = false
    /// True once the running oMLX has answered its health check.
    private var ready = false
    /// The ceiling oMLX holds now, in GiB (`ceilingGiB(_:)`), or nil when
    /// it isn't running.
    public private(set) var heldCeilingGiB: Double?
    public private(set) var folders: OmlxFolders?
    public private(set) var lastExit: String?

    public init(supervisor: Supervisor, layout: EngineLayout = EngineLayout(), key: EngineKey,
                logsDir: URL = AppPaths.logsDir, startupLimit: Duration = .seconds(120)) {
        self.supervisor = supervisor
        self.layout = layout
        self.key = key
        self.logsDir = logsDir
        self.startupLimit = startupLimit
    }

    public var isRunning: Bool { process.map { !$0.hasExited } ?? false }

    public var baseURL: URL? {
        guard let port, isRunning else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    public var apiKey: String { key.value }

    public func lastLines(_ n: Int = 20) -> [String] { Array(recentLines.suffix(n)) }

    // MARK: Start and stop

    /// Starts oMLX on `folders` if it isn't running. A running oMLX on other
    /// folders is the caller's to restart (changing folders unloads every
    /// model in oMLX, so it's done only while idle, plan §7).
    public func ensureRunning(_ folders: OmlxFolders, ceilingBytes: Int64) async throws {
        if isRunning, self.folders == folders { return }
        if isRunning { await stop() }
        guard let exe = layout.currentExecutable(.omlx, name: "omlx") else { throw OmlxEngineError.notInstalled }
        guard let port = OptiqEngine.freePort() else { throw OmlxEngineError.failedToStart("no free port") }

        let home = layout.home(.omlx)
        try? FileManager.default.createDirectory(at: home.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        // Both must succeed before oMLX starts: a pin left on disk would
        // reload a model by itself, and the settings file sets the ceiling
        // without ever holding the key.
        try Self.clearPins(base: home)
        try Self.writeSettings(base: home, ceilingBytes: ceilingBytes)
        heldCeilingGiB = nil
        ready = false

        var env = EngineEnvironment.engine(.omlx, layout: layout)
        // oMLX 0.7.3 writes a cluster helper script to Path.home()/.omlx/bin
        // at every start, whatever OMLX_BASE_PATH says (server.py:561–577,
        // cluster/worker_shim.py). Python's Path.home() reads HOME, so oMLX's
        // home is its own folder inside mlx-bar's: nothing lands in ~/.omlx.
        env["HOME"] = home.path
        env["OMLX_HOST"] = AppConfig.host
        env["OMLX_PORT"] = String(port)
        env["OMLX_API_KEY"] = key.value
        env["OMLX_MODEL_DIR"] = folders.modelDirs.map(\.path).joined(separator: ",")
        env["OMLX_HF_CACHE_ENABLED"] = folders.hfCache == nil ? "false" : "true"
        if let cache = folders.hfCache { env["HF_HUB_CACHE"] = cache.path }
        env["OMLX_SSD_CACHE_MAX_SIZE"] = Self.ssdCacheMax
        env["OMLX_LOG_DIR"] = home.appendingPathComponent("logs").path
        env["HF_HUB_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["PYTHONUNBUFFERED"] = "1"

        let log = logsDir.appendingPathComponent("omlx.log")
        LogFiles.rotateIfLarge(log)
        let command = SupervisedCommand(
            executable: exe, arguments: ["serve"], environment: env,
            workingDirectory: EngineEnvironment.workingDirectory(.omlx, layout: layout),
            label: "omlx serve", engine: .omlx, engineVersion: layout.currentFolderName(.omlx), logFile: log
        )
        let process: SupervisedProcess
        do { process = try supervisor.start(command) } catch {
            throw OmlxEngineError.failedToStart(String(describing: error))
        }
        self.process = process
        self.port = port
        self.folders = folders
        expectingExit = false
        recentLines = []
        Task { [weak self] in for await line in process.lines { await self?.keep(line) } }
        Task { [weak self] in
            let exit = await process.waitForExit()
            await self?.exited(process, exit)
        }

        let deadline = ContinuousClock.now + startupLimit
        while ContinuousClock.now < deadline {
            if Task.isCancelled { await stop(); throw CancellationError() }
            if process.hasExited {
                let lines = recentLines.suffix(15).joined(separator: "\n")
                await stop()
                throw OmlxEngineError.failedToStart(lines.isEmpty ? "it exited at once" : lines)
            }
            if await healthy() {
                // oMLX saves its settings file, key included, during its
                // first start on a fresh home (a new `secret_key`, and
                // detected server aliases: server.py:516–533, 2528–2533).
                // Both happen before it answers, so the file is rewritten
                // without the key now; if that fails, oMLX doesn't run (R2,
                // consultation 7).
                do { try Self.writeSettings(base: home, ceilingBytes: ceilingBytes) } catch {
                    await stop()
                    throw OmlxEngineError.failedToStart("its settings file couldn't be cleared of the key: \(error)")
                }
                ready = true
                heldCeilingGiB = Self.ceilingGiB(ceilingBytes)
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let lines = recentLines.suffix(15).joined(separator: "\n")
        await stop()
        throw OmlxEngineError.neverHealthy(seconds: Int(startupLimit.components.seconds), lastLines: lines)
    }

    /// Stops oMLX, bounded like optiq's stop.
    public func stop() async {
        guard let process else { return }
        expectingExit = true
        process.stop()
        let first = FirstOf<Bool>()
        let waiter = Task { _ = await process.waitForExit(); first.settle(true) }
        let timer = Task { try? await Task.sleep(for: .seconds(20)); first.settle(false) }
        let exited = await first.value()
        waiter.cancel()
        timer.cancel()
        if !exited {
            if let record = SupervisorRecordStore.all(runDir: supervisor.runDir).first(where: { $0.id == process.id }),
               let child = record.child {
                kill(-child.pid, SIGKILL)
            }
            kill(process.helperPID, SIGKILL)
        }
        self.process = nil
        self.port = nil
        ready = false
        heldCeilingGiB = nil
    }

    /// Every process in oMLX's group, measured.
    public func footprint() -> Int64? {
        guard let process,
              let record = SupervisorRecordStore.all(runDir: supervisor.runDir).first(where: { $0.id == process.id }),
              let child = record.child else { return nil }
        let pids = ProcessIdentity.members(ofGroup: child.pid)
        let total = (pids.isEmpty ? [child.pid] : pids).compactMap(SystemMemory.footprint(pid:)).reduce(0, +)
        return total > 0 ? total : nil
    }

    /// The engine's lifetime peak footprint, summed over its group.
    public func peakFootprint() -> Int64? {
        guard let process,
              let record = SupervisorRecordStore.all(runDir: supervisor.runDir).first(where: { $0.id == process.id }),
              let child = record.child else { return nil }
        let pids = ProcessIdentity.members(ofGroup: child.pid)
        let total = (pids.isEmpty ? [child.pid] : pids).compactMap(SystemMemory.lifetimePeakFootprint(pid:)).reduce(0, +)
        return total > 0 ? total : nil
    }

    private func keep(_ line: String) {
        recentLines.append(line)
        if recentLines.count > 200 { recentLines.removeFirst(recentLines.count - 200) }
    }

    private func exited(_ which: SupervisedProcess, _ exit: SupervisedExit) {
        guard which === process, !expectingExit else { return }
        lastExit = "oMLX stopped on its own: \(exit)."
        process = nil
        port = nil
        ready = false
        heldCeilingGiB = nil
    }

    // MARK: Pins on disk

    /// Clears `is_pinned` for every model in oMLX's saved model settings.
    /// Only ever called while oMLX is stopped. Fails closed: a file that
    /// can't be read, written or verified stops the start (M5 review).
    static func clearPins(base: URL) throws {
        let url = base.appendingPathComponent("model_settings.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = FileManager.default.contents(atPath: url.path),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw OmlxEngineError.failedToStart("oMLX's model settings couldn't be read to clear its pins")
        }
        func clear(_ value: Any) -> Any {
            if var dict = value as? [String: Any] {
                if dict["is_pinned"] != nil { dict["is_pinned"] = false }
                for (k, v) in dict { dict[k] = clear(v) }
                return dict
            }
            if let array = value as? [Any] { return array.map(clear) }
            return value
        }
        let cleared = clear(root)
        try JSONSerialization.data(withJSONObject: cleared, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
        guard let back = FileManager.default.contents(atPath: url.path),
              !String(decoding: back, as: UTF8.self).contains("\"is_pinned\" : true") else {
            throw OmlxEngineError.failedToStart("oMLX's saved pins couldn't be cleared")
        }
    }

    /// A ceiling in GiB, rounded down to half-GiB steps (never below 0.5).
    /// oMLX multiplies the field by 1024³ (admin/routes.py:1448). The steps
    /// keep small changes in optiq's measured footprint, refreshed after
    /// every answer, from calling oMLX's admin API each time; rounding
    /// down errs on the safe side.
    public static func ceilingGiB(_ bytes: Int64) -> Double {
        max(0.5, (Double(bytes) / 1_073_741_824 * 2).rounded(.down) / 2)
    }

    /// oMLX's global settings file, written by mlx-bar before each start
    /// and after each live ceiling change: the memory ceiling (its `custom`
    /// tier) and no API key. The key reaches oMLX only through its
    /// environment. Other settings oMLX keeps are left as they are;
    /// distributed inference stays off (R8). Fails closed: a file that
    /// still holds a key afterwards throws.
    static func writeSettings(base: URL, ceilingBytes: Int64) throws {
        let url = base.appendingPathComponent("settings.json")
        var root: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: url.path),
           let existing = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            root = existing
        }
        var auth = root["auth"] as? [String: Any] ?? [:]
        auth["api_key"] = NSNull()
        auth["skip_api_key_verification"] = false
        root["auth"] = auth
        var memory = root["memory"] as? [String: Any] ?? [:]
        memory["memory_guard_tier"] = "custom"
        memory["memory_guard_custom_ceiling_gb"] = ceilingGiB(ceilingBytes)
        root["memory"] = memory
        var server = root["server"] as? [String: Any] ?? [:]
        server["distributed_inference_enabled"] = false
        // Keep-alives as SSE comments (": keep-alive"), which mlx-bar's stall
        // watch can tell apart from an answer; oMLX's default sends empty
        // chunks that look like progress (R15, consultation 7).
        server["sse_keepalive_mode"] = "comment"
        root["server"] = server
        try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        guard let back = FileManager.default.contents(atPath: url.path),
              let read = (try? JSONSerialization.jsonObject(with: back)) as? [String: Any],
              let readAuth = read["auth"] as? [String: Any],
              readAuth["api_key"] is NSNull else {
            throw OmlxEngineError.admin("oMLX's settings file couldn't be cleared of the key")
        }
    }

    /// Changes oMLX's memory ceiling while it runs (plan §7: it follows
    /// what optiq and Apple's model count). Does nothing if oMLX isn't up
    /// yet or already holds this step.
    ///
    /// oMLX's only live route for the ceiling, POST /admin/api/global-
    /// settings, applies it and then saves the whole settings file *with
    /// mlx-bar's per-launch key in it* before answering (admin/routes.py:
    /// 5070, 5905). So mlx-bar rewrites the file without the key the moment
    /// the call returns, whether it succeeded or not. The key sits on disk
    /// for that moment only, in a 0600 file inside mlx-bar's folder, and is
    /// worthless once mlx-bar quits (Fares's call, 2026-11-16, over keeping
    /// the ceiling fixed at start).
    public func setCeiling(bytes: Int64) async throws {
        let gib = Self.ceilingGiB(bytes)
        guard ready, isRunning, heldCeilingGiB != gib, let started = process else { return }
        let home = layout.home(.omlx)
        var failure: Error?
        do {
            _ = try await request("POST", "/admin/api/global-settings",
                                  json: ["memory_guard_tier": "custom", "memory_guard_custom_ceiling_gb": gib])
        } catch { failure = error }
        // A restart while the call was out wrote its own clean settings
        // (stop() waits for the old oMLX to exit, so its save came first)
        // and holds its own ceiling. Otherwise the file is cleaned, even if
        // oMLX stopped meanwhile.
        if let now = process, now !== started { return }
        try Self.writeSettings(base: home, ceilingBytes: bytes)
        if let failure { throw failure }
        if process === started { heldCeilingGiB = gib }
    }

    /// Notes a line in oMLX's recent output, which Diagnostics shows.
    public func note(_ line: String) { keep("mlx-bar: " + line) }

    // MARK: Admin

    public func status() async throws -> [OmlxModelStatus] {
        let data = try await request("GET", "/v1/models/status")
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else { throw OmlxEngineError.admin("unreadable status") }
        return models.compactMap { m in
            guard let id = m["id"] as? String else { return nil }
            return OmlxModelStatus(
                id: id, loaded: (m["loaded"] as? Bool) ?? false, loading: (m["is_loading"] as? Bool) ?? false,
                pinned: (m["pinned"] as? Bool) ?? false, modelPath: m["model_path"] as? String,
                sourcePath: m["source_path"] as? String, maxContextWindow: m["max_context_window"] as? Int,
                modelType: m["model_type"] as? String
            )
        }
    }

    /// The folders oMLX actually reads (its `effective_model_dirs`). A GET,
    /// so oMLX writes nothing.
    public func effectiveModelDirs() async throws -> [String] {
        let data = try await request("GET", "/admin/api/global-settings")
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw OmlxEngineError.admin("unreadable global settings")
        }
        let found = (obj["effective_model_dirs"] as? [String])
            ?? ((obj["model"] as? [String: Any])?["effective_model_dirs"] as? [String])
        guard let found else { throw OmlxEngineError.admin("oMLX didn't report its folders") }
        return found
    }

    /// The name oMLX knows the model in `folder` by, found by its path.
    public func id(forFolder folder: URL) async throws -> String? {
        let want = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return try await status().first { s in
            guard let path = s.sourcePath ?? s.modelPath else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path == want
        }?.id
    }

    /// Pins (or unpins) a model and confirms the pin took.
    public func pin(_ id: String, _ on: Bool) async throws {
        _ = try await request("PUT", "/admin/api/models/\(Self.escape(id))/settings", json: ["is_pinned": on])
        guard let s = try await status().first(where: { $0.id == id }), s.pinned == on else {
            throw OmlxEngineError.admin("the pin on \(id) didn't take")
        }
    }

    /// Sets a chat model's context cap and reads it back.
    public func setContextCap(_ id: String, _ cap: Int) async throws {
        _ = try await request("PUT", "/admin/api/models/\(Self.escape(id))/settings", json: ["max_context_window": cap])
        guard let s = try await status().first(where: { $0.id == id }), s.maxContextWindow == cap else {
            throw OmlxEngineError.admin("the context cap on \(id) didn't take")
        }
    }

    /// Loads a model; oMLX's route blocks until it's loaded.
    public func load(_ id: String) async throws {
        _ = try await request("POST", "/v1/models/\(Self.escape(id))/load", timeout: 900)
    }

    /// Unloads a model and waits until oMLX's status shows it gone. A 409
    /// (still loading) waits for the load to end (plan §7).
    public func unload(_ id: String) async throws {
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            do {
                _ = try await request("POST", "/v1/models/\(Self.escape(id))/unload")
            } catch OmlxEngineError.admin(let why) where why.hasPrefix("409") {
                try await Task.sleep(for: .seconds(1))
                continue
            }
            while ContinuousClock.now < deadline {
                if try await status().first(where: { $0.id == id })?.loaded != true { return }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        throw OmlxEngineError.admin("\(id) didn't unload within 120 seconds")
    }

    // MARK: HTTP

    private func healthy() async -> Bool {
        guard let port else { return false }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        req.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: req) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func request(_ method: String, _ path: String, json: [String: Any]? = nil, timeout: TimeInterval = 30) async throws -> Data {
        guard let base = baseURL, let url = URL(string: base.absoluteString + path) else {
            throw OmlxEngineError.admin("oMLX isn't running")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("Bearer \(key.value)", forHTTPHeaderField: "Authorization")
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let detail = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["detail"] as? String
            throw OmlxEngineError.admin("\(code) \(detail ?? String(decoding: data.prefix(200), as: UTF8.self))")
        }
        return data
    }

    static func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }
}
