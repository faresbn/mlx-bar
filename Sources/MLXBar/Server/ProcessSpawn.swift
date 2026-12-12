// SPDX-License-Identifier: Apache-2.0
//
// Detached child spawn.
//
// Not derived from oMLX. oMLX uses Foundation's `Process` and reaps the child
// on quit — its server is app-owned by design. We need the opposite: the
// served model must outlive the app so quitting doesn't drop a 27B out of RAM,
// and so a relaunch can re-adopt it.
//
// `posix_spawn` with POSIX_SPAWN_SETSID gives the child its own session and
// process group, so a signal delivered to the app's group (Ctrl-C in a dev
// terminal, a group-wide SIGTERM) doesn't reach it. The cost is that we give
// up `Process.terminationHandler` — which is fine, because an adopted server
// from a previous launch never had one anyway. ServerProcess polls `kill(pid,
// 0)` for both cases, so owned and adopted servers take one code path.

import Foundation
import MLXBarCore
import Darwin

enum ProcessSpawn {
    enum SpawnError: Error, CustomStringConvertible {
        case notExecutable(String)
        case logUnavailable(String, Int32)
        case spawnFailed(Int32)

        var description: String {
            switch self {
            case .notExecutable(let path):
                return "Not executable: \(path)"
            case .logUnavailable(let path, let code):
                return "Cannot open log at \(path): \(String(cString: strerror(code)))"
            case .spawnFailed(let code):
                return "posix_spawn failed: \(String(cString: strerror(code)))"
            }
        }
    }

    /// Spawn `executable` detached, with stdout+stderr appended to `logPath`
    /// and stdin on /dev/null. Returns the child PID.
    ///
    /// The child is *not* waited on. It reparents to launchd when we exit,
    /// which is exactly what "keep serving on quit" needs. That does mean the
    /// child becomes a zombie for as long as we live if it exits first — so
    /// `ServerProcess` calls `reapIfExited` on its poll tick.
    static func spawnDetached(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        logPath: String
    ) throws -> pid_t {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw SpawnError.notExecutable(executable.path)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        // 0600, not 0644: `optiq serve` logs request activity, so the file can
        // contain prompt content. Nothing else on the machine needs to read it.
        posix_spawn_file_actions_addopen(
            &actions, 1, logPath,
            O_WRONLY | O_CREAT | O_APPEND,
            S_IRUSR | S_IWUSR
        )
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // SETSID detaches the child from our session; CLOEXEC_DEFAULT keeps
        // our open descriptors (log handles, sockets) out of the child.
        posix_spawnattr_setflags(
            &attr,
            Int16(setsidFlag | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )

        let argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable.path, &actions, &attr, argv, envp)
        guard rc == 0 else { throw SpawnError.spawnFailed(rc) }
        return pid
    }

    /// POSIX_SPAWN_SETSID isn't surfaced by every SDK's Swift overlay; the
    /// value is stable ABI in <spawn.h>.
    private static let setsidFlag: Int32 = 0x0400

    // MARK: - Liveness

    /// True when the PID names a live process we're allowed to signal.
    /// `EPERM` counts as alive: the process exists, it just isn't ours.
    static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Non-blocking reap so a child that exits while we're still running
    /// doesn't linger as a zombie. No-op for adopted PIDs (not our children —
    /// `waitpid` returns ECHILD, which we ignore).
    @discardableResult
    static func reapIfExited(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var status: Int32 = 0
        return waitpid(pid, &status, WNOHANG) == pid
    }

    /// How long to keep checking after SIGKILL before giving up.
    ///
    /// A single fixed sleep here is not enough. A server killed mid-boot can
    /// be inside MLX/Metal initialisation, where the kernel defers the signal
    /// until the current operation completes — observed taking well over a
    /// second. The old code slept 300 ms, then reported failure while the
    /// process was still on its way out, which meant `reapSync` on quit could
    /// claim it had failed to stop a server that then died a moment later.
    private static let killGraceSeconds: TimeInterval = 3

    /// SIGTERM, wait up to `timeout`, then SIGKILL. Returns true once gone.
    static func terminate(_ pid: pid_t, timeout: TimeInterval) async -> Bool {
        guard pid > 0 else { return true }
        if kill(pid, SIGTERM) != 0 && errno == ESRCH { return true }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            reapIfExited(pid)
            if !isAlive(pid) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }

        kill(pid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(killGraceSeconds)
        while Date() < killDeadline {
            reapIfExited(pid)
            if !isAlive(pid) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Synchronous variant for signal handlers and `applicationWillTerminate`,
    /// which have no runloop left to await on.
    @discardableResult
    static func terminateSync(_ pid: pid_t, timeout: TimeInterval = 5) -> Bool {
        guard pid > 0 else { return true }
        if kill(pid, SIGTERM) != 0 && errno == ESRCH { return true }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            reapIfExited(pid)
            if !isAlive(pid) { return true }
            usleep(100_000)
        }

        kill(pid, SIGKILL)
        let killDeadline = Date().addingTimeInterval(killGraceSeconds)
        while Date() < killDeadline {
            reapIfExited(pid)
            if !isAlive(pid) { return true }
            usleep(100_000)
        }
        return false
    }

    // MARK: - Identity

    /// The child's full argv as `ps` reports it. Used by adoption to prove a
    /// recorded PID is still *our* optiq server and not a recycled PID.
    static func commandLine(for pid: pid_t) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-p", String(pid), "-o", "command="]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do { try proc.run() } catch { return nil }

        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        proc.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }
}
