// SPDX-License-Identifier: Apache-2.0
//
// The supervising helper: mlx-bar's own binary, run as `mlx-bar --supervise`
// (plan §3 and §5; §11, R11 and R32).
//
// Every process mlx-bar starts runs under one: installs, checks, downloads and
// engines. Its job is that nothing mlx-bar started outlives mlx-bar, however
// mlx-bar ends, a quit, a crash or a force-quit.
//
// Startup handshake, in this order:
//   1. Check mlx-bar (the parent named on the command line, by pid and start
//      time) is alive, and write the run record with the helper's and
//      mlx-bar's identities.
//   2. Start watching mlx-bar's exit (kqueue).
//   3. Only then start the supervised process, in a new process group, and
//      add its identity to the record.
//   If mlx-bar is gone at any step, the helper exits without starting
//   anything, or stops what it just started.
//
// Stopping, when mlx-bar exits, asks (SIGTERM to the helper) or a time limit
// runs out: SIGTERM to the whole group, up to 10 seconds, then SIGKILL, and
// keep checking until every process in the group is gone, even when the
// leader exited first. Only then is the record deleted. When the leader exits
// by itself, anything it left in its group is stopped the same way.
//
// A helper that dies leaves its record behind; the next launch's sweep
// (SupervisorSweep) stops the group by it.
//
// R11: `MLXBarMain.main()` checks for `--supervise` before any app code, so a
// helper never creates an NSApplication or a menu-bar item. This file uses
// only Foundation and Darwin.
//
// Command line (built by Supervisor; not meant to be typed):
//   mlx-bar --supervise --run-dir DIR --id ID --parent-pid PID --parent-start µS
//           --label TEXT [--engine E --engine-version V] [--time-limit S]
//           [--grace S] [--cwd DIR] [--handshake-delay-ms MS] -- EXE [ARGS…]
// The supervised process inherits the helper's environment, standard output
// and standard error. Keys travel only there, never in these arguments.

import Darwin
import Foundation

/// The helper's exit status. The supervised process's own status passes
/// through unchanged (signals as 128 + signal number); these values are
/// reserved for the helper.
public enum SupervisorExitCode: Int32, Sendable {
    /// mlx-bar was gone before or while starting, or exited while the process
    /// ran; the process was stopped.
    case parentGone = 200
    /// The time limit ran out; the process was stopped.
    case timedOut = 201
    /// mlx-bar asked the helper to stop the process.
    case stoppedOnRequest = 202
    /// The helper couldn't run: bad arguments or no run record.
    case helperFailed = 203
    /// The supervised program couldn't be started.
    case spawnFailed = 204
}

public enum SupervisorHelper {
    public static let flag = "--supervise"

    /// True when this process was started as a helper. Checked first thing in
    /// main(), before any app code (R11).
    public static func isRequested(_ arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.count > 1 && arguments[1] == flag
    }

    /// Runs the helper and exits with its status.
    public static func main(_ arguments: [String] = CommandLine.arguments) -> Never {
        exit(run(arguments))
    }

    struct Options {
        var runDir: URL?
        var id: String?
        var parentPID: Int32?
        var parentStart: UInt64?
        var label = ""
        var engine: EngineID?
        var engineVersion: String?
        var timeLimit: Int?
        var grace: Double = 10
        var cwd: String?
        var handshakeDelayMS: Int = 0
        var command: [String] = []
    }

    static func parse(_ arguments: [String]) -> Options? {
        var o = Options()
        var i = 2
        func value() -> String? {
            guard i + 1 < arguments.count else { return nil }
            i += 1
            return arguments[i]
        }
        while i < arguments.count {
            let a = arguments[i]
            switch a {
            case "--": o.command = Array(arguments[(i + 1)...]); i = arguments.count; continue
            case "--run-dir": guard let v = value() else { return nil }; o.runDir = URL(fileURLWithPath: v, isDirectory: true)
            case "--id": o.id = value()
            case "--parent-pid": o.parentPID = value().flatMap { Int32($0) }
            case "--parent-start": o.parentStart = value().flatMap { UInt64($0) }
            case "--label": o.label = value() ?? ""
            case "--engine": o.engine = value().flatMap { EngineID(rawValue: $0) }
            case "--engine-version": o.engineVersion = value()
            case "--time-limit": o.timeLimit = value().flatMap { Int($0) }
            case "--grace": o.grace = value().flatMap { Double($0) } ?? 10
            case "--cwd": o.cwd = value()
            case "--handshake-delay-ms": o.handshakeDelayMS = value().flatMap { Int($0) } ?? 0
            default: return nil
            }
            i += 1
        }
        guard o.runDir != nil, let id = o.id, !id.isEmpty, !id.contains("/"),
              o.parentPID != nil, o.parentStart != nil,
              let exe = o.command.first, exe.hasPrefix("/") else { return nil }
        return o
    }

    static func complain(_ message: String) {
        FileHandle.standardError.write(Data("mlx-bar supervise: \(message)\n".utf8))
    }

    // MARK: - Run

    static func run(_ arguments: [String]) -> Int32 {
        guard let o = parse(arguments), let runDir = o.runDir, let id = o.id,
              let ppid = o.parentPID, let pstart = o.parentStart else {
            complain("bad arguments")
            return SupervisorExitCode.helperFailed.rawValue
        }
        let parent = ProcessIdentity(pid: ppid, startMicros: pstart)

        // 1. mlx-bar still here? Then the record, before anything starts.
        guard parent.isAlive else { return SupervisorExitCode.parentGone.rawValue }
        var record = SupervisorRecord(
            id: id, label: o.label, engine: o.engine, engineVersion: o.engineVersion,
            helper: .current, parent: parent
        )
        do { try SupervisorRecordStore.write(record, runDir: runDir) } catch {
            complain("can't write the run record: \(error)")
            return SupervisorExitCode.helperFailed.rawValue
        }
        let finish: (Int32) -> Int32 = { code in
            SupervisorRecordStore.remove(id: id, runDir: runDir)
            return code
        }

        // 2. Watch mlx-bar, and take stop requests as kqueue events.
        let kq = kqueue()
        guard kq >= 0 else { complain("kqueue failed"); return finish(SupervisorExitCode.helperFailed.rawValue) }
        // Signals arrive as kqueue events only if they aren't blocked; a
        // helper started by an older mlx-bar could inherit a blocking mask.
        var unblock = sigset_t()
        sigemptyset(&unblock)
        for sig in [SIGTERM, SIGINT, SIGHUP] { sigaddset(&unblock, sig) }
        sigprocmask(SIG_UNBLOCK, &unblock, nil)
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            _ = register(kq, ident: UInt(sig), filter: EVFILT_SIGNAL, fflags: 0)
        }
        signal(SIGPIPE, SIG_IGN)
        if !register(kq, ident: UInt(ppid), filter: EVFILT_PROC, fflags: UInt32(NOTE_EXIT)) {
            return finish(SupervisorExitCode.parentGone.rawValue)
        }

        if o.handshakeDelayMS > 0 { usleep(useconds_t(o.handshakeDelayMS) * 1000) }

        // 3. Only now the supervised process, if mlx-bar is still here and
        // hasn't asked to stop.
        if !parent.isAlive || pendingEvent(kq) != nil {
            return finish(SupervisorExitCode.parentGone.rawValue)
        }
        let childPID: pid_t
        switch spawn(o.command, cwd: o.cwd) {
        case .success(let pid): childPID = pid
        case .failure(let message):
            complain("can't start \(o.command[0]): \(message)")
            return finish(SupervisorExitCode.spawnFailed.rawValue)
        }
        record.child = ProcessIdentity.of(pid: childPID) ?? ProcessIdentity(pid: childPID, startMicros: 0)
        let group = Group(pgid: childPID, grace: o.grace)
        // Without the child in the record, a sweep after this helper died
        // couldn't find the child to stop it, so a launch that can't record
        // it is undone (R32, consultation 7).
        do { try SupervisorRecordStore.write(record, runDir: runDir) } catch {
            complain("can't record \(o.command[0])'s process: \(error)")
            if group.stopAll() { return finish(SupervisorExitCode.helperFailed.rawValue) }
            // It survived being stopped: this helper keeps supervising it, so
            // it still stops with mlx-bar (peer re-check).
        }

        let childWatched = register(kq, ident: UInt(childPID), filter: EVFILT_PROC, fflags: UInt32(NOTE_EXIT))
        if let limit = o.timeLimit, limit > 0 {
            _ = register(kq, ident: 1, filter: EVFILT_TIMER, fflags: UInt32(NOTE_SECONDS), data: limit)
        }
        // mlx-bar may have gone while the child was starting.
        if !parent.isAlive {
            return group.stopAll() ? finish(SupervisorExitCode.parentGone.rawValue) : SupervisorExitCode.parentGone.rawValue
        }
        if !childWatched, let status = group.reapLeader(blocking: true) {
            // It exited before it could be watched.
            return group.stopAll() ? finish(status) : status
        }

        // 4. Wait for whichever comes first.
        while true {
            var event = kevent()
            let n = kevent(kq, nil, 0, &event, 1, nil)
            if n < 0 { if errno == EINTR { continue }; break }
            if n == 0 { continue }
            switch Int32(event.filter) {
            case EVFILT_PROC where event.ident == UInt(childPID):
                let status = group.reapLeader(blocking: true) ?? 0
                return group.stopAll() ? finish(status) : status
            case EVFILT_PROC:
                return group.stopAll() ? finish(SupervisorExitCode.parentGone.rawValue) : SupervisorExitCode.parentGone.rawValue
            case EVFILT_SIGNAL:
                return group.stopAll() ? finish(SupervisorExitCode.stoppedOnRequest.rawValue) : SupervisorExitCode.stoppedOnRequest.rawValue
            case EVFILT_TIMER:
                return group.stopAll() ? finish(SupervisorExitCode.timedOut.rawValue) : SupervisorExitCode.timedOut.rawValue
            default:
                continue
            }
        }
        _ = group.stopAll()
        return finish(SupervisorExitCode.helperFailed.rawValue)
    }

    // MARK: - The supervised group

    /// The supervised process's group: its leader is the process the helper
    /// started, and every descendant that didn't leave the group.
    final class Group {
        let pgid: pid_t
        let grace: Double
        private var leaderStatus: Int32?

        init(pgid: pid_t, grace: Double) {
            self.pgid = pgid
            self.grace = grace
        }

        /// The leader's exit status once it has exited (and is reaped).
        @discardableResult
        func reapLeader(blocking: Bool) -> Int32? {
            if let s = leaderStatus { return s }
            var raw: Int32 = 0
            let r = waitpid(pgid, &raw, blocking ? 0 : WNOHANG)
            if r == pgid {
                leaderStatus = SupervisorHelper.exitCode(fromWaitStatus: raw)
            } else if r == -1 && errno == ECHILD {
                leaderStatus = leaderStatus ?? 0
            }
            return leaderStatus
        }

        private func gone() -> Bool {
            reapLeader(blocking: false)
            return !ProcessIdentity.groupExists(pgid)
        }

        /// SIGTERM to the group, `grace` seconds, then SIGKILL, until the
        /// group is empty. False if processes were still there after a minute
        /// of SIGKILLs; the record is then kept for the next launch's sweep.
        func stopAll() -> Bool {
            if gone() { return true }
            kill(-pgid, SIGTERM)
            let soft = Date().addingTimeInterval(grace)
            while Date() < soft {
                if gone() { return true }
                usleep(50_000)
            }
            let hard = Date().addingTimeInterval(60)
            while Date() < hard {
                kill(-pgid, SIGKILL)
                if gone() { return true }
                usleep(100_000)
            }
            SupervisorHelper.complain("processes in group \(pgid) survived SIGKILL; leaving the record for the sweep")
            return false
        }
    }

    /// A waitpid status as a shell would report it.
    static func exitCode(fromWaitStatus raw: Int32) -> Int32 {
        let sig = raw & 0x7f
        if sig == 0 { return (raw >> 8) & 0xff }
        return 128 + sig
    }

    // MARK: - kqueue

    static func register(_ kq: Int32, ident: UInt, filter: Int32, fflags: UInt32, data: Int = 0) -> Bool {
        var change = kevent()
        change.ident = ident
        change.filter = Int16(filter)
        change.flags = UInt16(EV_ADD | EV_ENABLE)
        change.fflags = fflags
        change.data = data
        return kevent(kq, &change, 1, nil, 0, nil) == 0
    }

    /// An event already waiting, without blocking.
    static func pendingEvent(_ kq: Int32) -> kevent? {
        var event = kevent()
        var zero = timespec(tv_sec: 0, tv_nsec: 0)
        return kevent(kq, nil, 0, &event, 1, &zero) > 0 ? event : nil
    }

    // MARK: - Spawning

    enum SpawnResult {
        case success(pid_t)
        case failure(String)
    }

    /// Starts the command in a new process group, with default signal
    /// handling (the helper ignores SIGTERM itself, and ignored signals would
    /// otherwise carry over), inheriting only standard input, output and
    /// error.
    static func spawn(_ command: [String], cwd: String?) -> SpawnResult {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] { posix_spawn_file_actions_addinherit_np(&actions, fd) }
        if let cwd { posix_spawn_file_actions_addchdir(&actions, cwd) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setpgroup(&attr, 0)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setflags(&attr, Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        ))

        let argv = command.map { strdup($0) } + [nil]
        // The helper's own environment, which is exactly what mlx-bar gave it.
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, command[0], &actions, &attr, argv, envp)
        if rc != 0 { return .failure(String(cString: strerror(rc))) }
        return .success(pid)
    }
}
