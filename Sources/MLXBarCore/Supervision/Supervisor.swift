// SPDX-License-Identifier: Apache-2.0
//
// Starting a process under a supervising helper, from mlx-bar's side.
//
// `Supervisor.run` (or `start`) launches `mlx-bar --supervise … -- <command>`
// and hands back the command's output line by line and its exit. Every
// process mlx-bar starts goes through here (plan §11, R32): installs and
// repairs, the verification commands, downloads (M4) and engines (M3, M5).
//
// The command gets exactly the environment it's given, never mlx-bar's own
// by accident, and its standard output and error come back merged through
// one pipe. Cancelling the Swift task that awaits `run` stops the process.

import Darwin
import Foundation
import Synchronization

public struct SupervisedCommand: Sendable {
    public var executable: URL
    public var arguments: [String]
    /// The whole environment. Nothing is inherited implicitly.
    public var environment: [String: String]
    public var workingDirectory: URL?
    /// For short jobs: stop the process after this many seconds.
    public var timeLimit: Int?
    /// For diagnostics and the run record, e.g. "install optiq 0.8.2". Never
    /// a key.
    public var label: String
    /// Set for engine processes, so the run record says which version runs.
    public var engine: EngineID?
    public var engineVersion: String?
    /// Output is also appended here, owner-only.
    public var logFile: URL?

    public init(
        executable: URL, arguments: [String] = [], environment: [String: String],
        workingDirectory: URL? = nil, timeLimit: Int? = nil, label: String,
        engine: EngineID? = nil, engineVersion: String? = nil, logFile: URL? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.timeLimit = timeLimit
        self.label = label
        self.engine = engine
        self.engineVersion = engineVersion
        self.logFile = logFile
    }
}

public enum SupervisedExit: Sendable, Equatable, CustomStringConvertible {
    case exited(Int32)
    case signaled(Int32)
    case timedOut
    /// mlx-bar (the parent the helper watched) went away.
    case parentGone
    case stoppedOnRequest
    case helperFailed
    case spawnFailed

    public var succeeded: Bool { self == .exited(0) }

    init(helperWaitStatus raw: Int32) {
        if raw & 0x7f != 0 { self = .helperFailed; return }
        let code = (raw >> 8) & 0xff
        switch code {
        case SupervisorExitCode.parentGone.rawValue: self = .parentGone
        case SupervisorExitCode.timedOut.rawValue: self = .timedOut
        case SupervisorExitCode.stoppedOnRequest.rawValue: self = .stoppedOnRequest
        case SupervisorExitCode.helperFailed.rawValue: self = .helperFailed
        case SupervisorExitCode.spawnFailed.rawValue: self = .spawnFailed
        case 129..<200: self = .signaled(code - 128)
        default: self = .exited(code)
        }
    }

    public var description: String {
        switch self {
        case .exited(let c): return "exited with status \(c)"
        case .signaled(let s): return "stopped by signal \(s)"
        case .timedOut: return "ran past its time limit and was stopped"
        case .parentGone: return "stopped because mlx-bar went away"
        case .stoppedOnRequest: return "stopped"
        case .helperFailed: return "the supervising helper failed"
        case .spawnFailed: return "couldn't be started"
        }
    }
}

public struct SupervisedResult: Sendable {
    public var exit: SupervisedExit
    /// The output, line by line (the last `Supervisor.keptLines` of it).
    public var tail: [String]
}

public enum SupervisorError: Error, CustomStringConvertible {
    case helperMissing(String)
    case spawnFailed(String)

    public var description: String {
        switch self {
        case .helperMissing(let p): return "mlx-bar's supervising helper isn't at \(p)"
        case .spawnFailed(let m): return "couldn't start the supervising helper: \(m)"
        }
    }
}

/// Launches commands under the helper.
public final class Supervisor: Sendable {
    public static let keptLines = 5000

    /// mlx-bar's own executable, run with `--supervise`.
    public let helperExecutable: URL
    public let runDir: URL
    /// The process whose exit stops everything. mlx-bar itself, except in
    /// tests, which stand in a process they can kill.
    public let parent: ProcessIdentity

    public init(helperExecutable: URL, runDir: URL, parent: ProcessIdentity = .current) {
        self.helperExecutable = helperExecutable
        self.runDir = runDir
        self.parent = parent
    }

    /// The running app's: its own binary, and `run/` in the data folder.
    public static func appDefault() -> Supervisor {
        let exe = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return Supervisor(helperExecutable: exe, runDir: AppPaths.runDir)
    }

    // MARK: - Run to completion

    /// Runs the command and waits. Each output line goes to `onLine` as it
    /// arrives. Cancelling the calling task stops the process.
    public func run(
        _ command: SupervisedCommand,
        onLine: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> SupervisedResult {
        let process = try start(command)
        return await withTaskCancellationHandler {
            var tail: [String] = []
            for await line in process.lines {
                onLine(line)
                tail.append(line)
                if tail.count > Supervisor.keptLines { tail.removeFirst(tail.count - Supervisor.keptLines) }
            }
            let exit = await process.waitForExit()
            return SupervisedResult(exit: exit, tail: tail)
        } onCancel: {
            process.stop()
        }
    }

    // MARK: - Start

    public func start(_ command: SupervisedCommand) throws -> SupervisedProcess {
        try start(command, helperOptions: [])
    }

    /// As `start`, with extra helper options before the command (tests use
    /// `--handshake-delay-ms` and `--grace`).
    func start(_ command: SupervisedCommand, helperOptions: [String]) throws -> SupervisedProcess {
        guard FileManager.default.isExecutableFile(atPath: helperExecutable.path) else {
            throw SupervisorError.helperMissing(helperExecutable.path)
        }
        let id = UUID().uuidString.lowercased()
        var argv = [
            helperExecutable.path, SupervisorHelper.flag,
            "--run-dir", runDir.path,
            "--id", id,
            "--parent-pid", String(parent.pid),
            "--parent-start", String(parent.startMicros),
            "--label", command.label,
        ] + helperOptions
        if let e = command.engine { argv += ["--engine", e.rawValue] }
        if let v = command.engineVersion { argv += ["--engine-version", v] }
        if let t = command.timeLimit { argv += ["--time-limit", String(t)] }
        if let cwd = command.workingDirectory { argv += ["--cwd", cwd.path] }
        argv += ["--"] + [command.executable.path] + command.arguments
        return try SupervisedProcess.spawn(
            id: id, argv: argv, environment: command.environment, logFile: command.logFile
        )
    }
}

/// One supervised command, while it runs.
public final class SupervisedProcess: Sendable {
    /// The helper's pid. The command itself is its child.
    public let helperPID: pid_t
    /// The run record's id.
    public let id: String
    /// Output, line by line, until the pipe closes. One consumer.
    public let lines: AsyncStream<String>

    private struct State {
        var exit: SupervisedExit?
        var waiters: [CheckedContinuation<SupervisedExit, Never>] = []
    }
    private let state = Mutex(State())

    private init(helperPID: pid_t, id: String, lines: AsyncStream<String>) {
        self.helperPID = helperPID
        self.id = id
        self.lines = lines
    }

    /// Asks the helper to stop the command (SIGTERM, 10 s, SIGKILL, until
    /// its whole group is gone).
    public func stop() {
        if state.withLock({ $0.exit }) == nil { kill(helperPID, SIGTERM) }
    }

    public func waitForExit() async -> SupervisedExit {
        await withCheckedContinuation { cont in
            let done: SupervisedExit? = state.withLock { s in
                if let e = s.exit { return e }
                s.waiters.append(cont)
                return nil
            }
            if let done { cont.resume(returning: done) }
        }
    }

    public var hasExited: Bool { state.withLock { $0.exit != nil } }

    private func finished(_ exit: SupervisedExit) {
        let waiters = state.withLock { s -> [CheckedContinuation<SupervisedExit, Never>] in
            s.exit = exit
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume(returning: exit) }
    }

    static func spawn(id: String, argv: [String], environment: [String: String], logFile: URL?) throws -> SupervisedProcess {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw SupervisorError.spawnFailed(String(cString: strerror(errno))) }
        let (readFD, writeFD) = (fds[0], fds[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group, so a signal to mlx-bar's group (Ctrl-C in a
        // development terminal) doesn't reach it: the helper learns of
        // mlx-bar's exit by watching it instead.
        posix_spawnattr_setpgroup(&attr, 0)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        // An empty signal mask. Without it the helper inherits the mask of
        // whichever thread spawns it, and Swift's worker threads block
        // SIGTERM: a helper started from one would never see a stop request.
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, argv[0], &actions, &attr, cArgs, cEnv)
        close(writeFD)
        guard rc == 0 else {
            close(readFD)
            throw SupervisorError.spawnFailed(String(cString: strerror(rc)))
        }

        let (stream, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .unbounded)
        let process = SupervisedProcess(helperPID: pid, id: id, lines: stream)

        if let logFile {
            try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let reader = Thread {
            readLines(fd: readFD, logFile: logFile) { continuation.yield($0) }
            continuation.finish()
            close(readFD)
        }
        reader.name = "mlx-bar supervised output"
        reader.start()

        let helperPID = pid
        let waiter = Thread {
            var raw: Int32 = 0
            while waitpid(helperPID, &raw, 0) == -1 && errno == EINTR {}
            process.finished(SupervisedExit(helperWaitStatus: raw))
        }
        waiter.name = "mlx-bar supervised wait"
        waiter.start()
        return process
    }

    /// The size a supervised process's log may reach before it's rotated,
    /// while the process runs as well as at its start (R9, consultation 7).
    static let logLimitBytes: Int64 = 8_000_000

    /// Splits a byte stream into lines (on \n or \r, so progress bars that
    /// redraw with \r still arrive), writing everything to the log too. The
    /// log is rotated past `logLimitBytes`, keeping one earlier file.
    private static func readLines(fd: Int32, logFile: URL?, limit: Int64 = logLimitBytes, _ emit: (String) -> Void) {
        var logFD: Int32 = -1
        var logged: Int64 = 0
        func openLog() {
            guard let logFile else { return }
            LogFiles.rotateIfLarge(logFile, limitBytes: limit)
            logFD = open(logFile.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            logged = ((try? FileManager.default.attributesOfItem(atPath: logFile.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        openLog()
        defer { if logFD >= 0 { close(logFD) } }
        var pending = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 { if errno == EINTR { continue }; break }
            if n == 0 { break }
            if logFD >= 0 {
                _ = buffer.withUnsafeBytes { write(logFD, $0.baseAddress, n) }
                logged += Int64(n)
                if logged > limit {
                    close(logFD)
                    logFD = -1
                    openLog()
                }
            }
            for byte in buffer[0..<n] {
                if byte == 0x0a || byte == 0x0d {
                    if !pending.isEmpty { emit(String(decoding: pending, as: UTF8.self)) }
                    pending.removeAll(keepingCapacity: true)
                } else {
                    pending.append(byte)
                }
            }
        }
        if !pending.isEmpty { emit(String(decoding: pending, as: UTF8.self)) }
    }
}
