// SPDX-License-Identifier: Apache-2.0
//
// optiq under mlx-bar (plan §5, M3): one `optiq serve` process holding one
// model, run under the supervising helper, so a quit or crash of mlx-bar
// stops it (R32).
//
// - Private port, chosen free at each start; if it's taken between choosing
//   and starting, start again on another (R12).
// - The per-launch key in OPTIQ_API_KEY; optiq then refuses any request
//   without it (optiq/auth.py, check()).
// - OPTIQ_HOME inside mlx-bar's folder, no inherited OPTIQ_* variables, and
//   Hugging Face offline: a served model is read from disk, never fetched
//   (R8).
// - The start-up wait scales with the model: 60 s plus 10 s per GB (R14).
// - No auto-restart. When optiq exits on its own, the reason is recorded
//   (status 3 means generation died) and the next request reloads.
//
// Callers hold optiq's lease around every call here.

import Darwin
import Foundation

public enum OptiqEngineError: Error, Equatable, CustomStringConvertible {
    case notInstalled
    case failedToStart(String)
    case neverHealthy(seconds: Int, lastLines: String)

    public var description: String {
        switch self {
        case .notInstalled: "optiq isn't installed. Install it in Settings → Engines."
        case .failedToStart(let why): "optiq didn't start: \(why)"
        case .neverHealthy(let s, let lines): "optiq didn't become ready within \(s) seconds.\n\(lines)"
        }
    }
}

public struct OptiqStatus: Sendable, Equatable {
    public var modelID: String?
    public var port: Int?
    public var loading: Bool
    /// Why optiq last exited on its own, if it did.
    public var lastExit: String?
}

public actor OptiqEngine {
    private let supervisor: Supervisor
    private let layout: EngineLayout
    private let key: EngineKey
    private let logsDir: URL
    /// R14's start-up wait for a model of this size. Tests shorten it.
    private let startupLimit: @Sendable (Int64) -> Duration
    /// The private port for the next start. Tests hand out a taken one.
    private let choosePort: @Sendable () -> Int?

    private var process: SupervisedProcess?
    private var exitWatcher: Task<Void, Never>?
    private var expectingExit = false
    private var recentLines: [String] = []
    public private(set) var status = OptiqStatus(modelID: nil, port: nil, loading: false, lastExit: nil)

    public init(supervisor: Supervisor, layout: EngineLayout = EngineLayout(), key: EngineKey, logsDir: URL = AppPaths.logsDir,
                startupLimit: @escaping @Sendable (Int64) -> Duration = OptiqEngine.startupLimit(sizeBytes:),
                choosePort: @escaping @Sendable () -> Int? = OptiqEngine.freePort) {
        self.supervisor = supervisor
        self.layout = layout
        self.key = key
        self.logsDir = logsDir
        self.startupLimit = startupLimit
        self.choosePort = choosePort
    }

    /// R14: 60 s plus 10 s per GB of weights.
    public static func startupLimit(sizeBytes: Int64) -> Duration {
        .seconds(60 + Int((Double(sizeBytes) / 1e9 * 10).rounded(.up)))
    }

    public var residentModelID: String? { status.loading ? nil : status.modelID }
    public var isRunning: Bool { process != nil && !(process?.hasExited ?? true) }

    public var baseURL: URL? {
        guard let port = status.port, isRunning, !status.loading else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    public var apiKey: String { key.value }

    /// The engine's physical footprint: every process in its group.
    public func footprint() -> Int64? {
        guard let process else { return nil }
        guard let record = SupervisorRecordStore.all(runDir: supervisor.runDir).first(where: { $0.id == process.id }),
              let child = record.child else { return nil }
        let pids = ProcessIdentity.members(ofGroup: child.pid)
        let total = (pids.isEmpty ? [child.pid] : pids).compactMap(SystemMemory.footprint(pid:)).reduce(0, +)
        return total > 0 ? total : nil
    }

    // MARK: Start and stop

    /// Starts optiq on `model`, stopping whatever it held first, and waits
    /// until it answers /health.
    public func start(model: DiscoveredModel, override: ModelOverride, contextCap: Int, sizeBytes: Int64) async throws {
        await stop()
        guard let exe = layout.currentExecutable(.optiq, name: "optiq") else { throw OptiqEngineError.notInstalled }

        var lastError: Error = OptiqEngineError.failedToStart("no free port")
        for _ in 0..<2 {
            guard let port = choosePort() else { break }
            do {
                try await launch(exe: exe, model: model, override: override, contextCap: contextCap, port: port, sizeBytes: sizeBytes)
                return
            } catch let error as OptiqEngineError {
                lastError = error
                // Retry only when the port was taken between choosing it and
                // starting (optiq checks its port before loading, since 0.6.4).
                guard case .failedToStart(let why) = error, why.localizedCaseInsensitiveContains("address already in use")
                        || why.localizedCaseInsensitiveContains("port") else { throw error }
            }
        }
        throw lastError
    }

    private func launch(exe: URL, model: DiscoveredModel, override: ModelOverride, contextCap: Int, port: Int, sizeBytes: Int64) async throws {
        let plan = LaunchPlan.make(for: model, override: override, port: port, contextCap: contextCap)
        var env = EngineEnvironment.engine(.optiq, layout: layout)
        env["OPTIQ_API_KEY"] = key.value
        env["HF_HUB_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        try? FileManager.default.createDirectory(at: layout.home(.optiq).appendingPathComponent("tmp"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let log = logsDir.appendingPathComponent("optiq-\(AppPaths.slug(model.id)).log")
        LogFiles.rotateIfLarge(log)

        let command = SupervisedCommand(
            executable: exe, arguments: plan.arguments, environment: env,
            workingDirectory: EngineEnvironment.workingDirectory(.optiq, layout: layout),
            label: "optiq serve \(model.id)", engine: .optiq,
            engineVersion: layout.currentFolderName(.optiq), logFile: log
        )
        let process: SupervisedProcess
        do { process = try supervisor.start(command) } catch {
            throw OptiqEngineError.failedToStart(String(describing: error))
        }
        self.process = process
        expectingExit = false
        recentLines = []
        status = OptiqStatus(modelID: model.id, port: port, loading: true, lastExit: status.lastExit)
        Task { [weak self] in
            for await line in process.lines { await self?.keep(line) }
        }
        exitWatcher = Task { [weak self] in
            let exit = await process.waitForExit()
            await self?.exited(process, exit)
        }

        // R14: 60 s plus 10 s per GB of weights.
        let wait = startupLimit(sizeBytes)
        let limit = Int(wait.components.seconds)
        let deadline = ContinuousClock.now + wait
        while ContinuousClock.now < deadline {
            // The client that wanted this model left: stop loading it.
            if Task.isCancelled {
                await stop()
                throw CancellationError()
            }
            if process.hasExited {
                let lines = recentLines.suffix(15).joined(separator: "\n")
                await stop()
                throw OptiqEngineError.failedToStart(lines.isEmpty ? "it exited at once" : lines)
            }
            if await Self.healthy(port: port) {
                status.loading = false
                status.lastExit = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let lines = recentLines.suffix(15).joined(separator: "\n")
        await stop()
        throw OptiqEngineError.neverHealthy(seconds: limit, lastLines: lines)
    }

    /// Stops optiq and waits until every process in its group is gone.
    public func stop() async {
        guard let process else { return }
        expectingExit = true
        process.stop()
        // The helper's own escalation is bounded (SIGTERM, 10 s, SIGKILL);
        // waiting for the helper itself is bounded too. Past 20 s, the
        // helper and the engine's group are killed outright.
        let first = FirstOf<Bool>()
        let waiter = Task { _ = await process.waitForExit(); first.settle(true) }
        let timer = Task {
            try? await Task.sleep(for: .seconds(20))
            first.settle(false)
        }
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
        exitWatcher?.cancel()
        status = OptiqStatus(modelID: nil, port: nil, loading: false, lastExit: status.lastExit)
    }

    public func lastLines(_ n: Int = 20) -> [String] { Array(recentLines.suffix(n)) }

    private func keep(_ line: String) {
        recentLines.append(line)
        if recentLines.count > 200 { recentLines.removeFirst(recentLines.count - 200) }
    }

    private func exited(_ which: SupervisedProcess, _ exit: SupervisedExit) {
        guard which === process, !expectingExit else { return }
        // Not asked to stop: record why. No auto-restart; the next request
        // reloads through the gate (plan §1).
        let why: String = switch exit {
        case .exited(3): "Generation died in optiq (exit status 3)."
        case .exited(let code): "optiq exited with status \(code)."
        case .signaled(let sig): "optiq was stopped by signal \(sig)."
        default: "optiq stopped: \(exit)."
        }
        process = nil
        status = OptiqStatus(modelID: nil, port: nil, loading: false, lastExit: why)
    }

    // MARK: Helpers

    /// A free port on 127.0.0.1, from the kernel.
    public static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bound == 0 else { return nil }
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { return nil }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    /// /health needs no key (optiq/auth.py `_OPEN_PATHS`). 200 = ready;
    /// 503 = still loading.
    static func healthy(port: Int) async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/health")!)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}

/// Logs are capped and rotated, the engines' own included (plan §11, R9).
public enum LogFiles {
    public static func rotateIfLarge(_ url: URL, limitBytes: Int64 = 8_000_000) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber,
              size.int64Value > limitBytes else { return }
        let previous = url.deletingPathExtension().appendingPathExtension("1.log")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: url, to: previous)
    }
}
