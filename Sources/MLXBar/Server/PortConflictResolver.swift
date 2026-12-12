// SPDX-License-Identifier: Apache-2.0
//
// Derived from oMLX (https://github.com/jundot/omlx), Apache-2.0,
//   apps/omlx-mac/Sources/Server/PortConflictResolver.swift
//   Copyright 2025 oMLX contributors
//
// Changes from the original:
//   • `isOMLXOnPortSync` → `isOptiqOnPortSync`. It reports only that *some*
//     mlx-lm-family server answers /health, not that it is OptiQ — /health
//     returns the same `{"status": "ok"}` for a plain `mlx_lm.server`. That
//     is why the conflict dialog names the owning process from `ps` rather
//     than asserting what it is.
//   • URLs are built optionally instead of force-unwrapped: `host` comes from
//     a hand-editable config, and a typo there must not be a crash.
//   • `PortConflict` carries the owner's command line, so a destructive
//     "quit it and start" can name what it is about to terminate.
//   • `probeHealth` unchanged in shape; the timeout is shorter because
//     mlx-lm's /health does no work (it never touches the model).
//   • `killExternal` retained, used when the user chooses to take the port.

import Foundation
import MLXBarCore
import Darwin

struct HealthProbeResult: Sendable, Equatable {
    let ok: Bool
    let url: String
    let latencyMs: Int
    let statusCode: Int?
    let errorDescription: String?
}

struct PortConflict: Sendable, Equatable {
    let pid: pid_t?
    /// True when whatever holds the port answers /health — i.e. it is an
    /// mlx-lm-family server, very likely an `optiq serve` we didn't spawn.
    let isOptiqLike: Bool
    /// The owning process's command line, so the app can name what it is about
    /// to kill. Offering "Stop It and Start" against a bare PID asks the user
    /// to approve terminating something they can't identify — and the port
    /// could equally be held by an unrelated dev server.
    let ownerCommand: String?

    /// Short form for a dialog: the executable's basename, without the full
    /// argument list.
    var ownerName: String? {
        guard let ownerCommand, let first = ownerCommand.split(separator: " ").first
        else { return nil }
        return String(first).split(separator: "/").last.map(String.init)
    }
}

struct PortConflictResolver: Sendable {
    let host: String
    let port: Int

    private let healthTimeout: TimeInterval = 3

    /// Optional, not force-unwrapped: `host` ultimately comes from
    /// `bindAddress` in a hand-editable config.json. A value with a space or
    /// a stray character makes `URL(string:)` return nil, and a `!` there
    /// would turn a typo in a text file into a crash on launch.
    private func url(path: String) -> URL? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = path
        return components.url
    }

    private var healthURL: URL? { url(path: "/health") }

    /// Reported instead of crashing when the configured address can't form a
    /// URL. The Server screen surfaces it as a failed probe.
    private var malformedAddressDescription: String {
        "Cannot build a URL for host \"\(host)\" port \(port) — check the address in Server settings."
    }

    // MARK: - Sync probes (cheap; called from start() before spawn)

    /// `connect()` to host:port; if it succeeds, the port is in use. Times out
    /// at 1s, fast enough to run synchronously before a spawn.
    func isPortInUseSync() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        if addr.sin_addr.s_addr == INADDR_NONE { return false }

        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { ptr in
                connect(fd, ptr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectResult == 0 { return true }
        if errno == EISCONN { return true }
        if errno == EINPROGRESS || errno == EWOULDBLOCK || errno == EALREADY {
            var fdset = fd_set()
            fdZero(&fdset)
            fdSet(fd, &fdset)
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            let sel = select(fd + 1, nil, &fdset, nil, &tv)
            if sel <= 0 { return false }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len)
            return soError == 0
        }
        return false   // ECONNREFUSED → free
    }

    /// `lsof -ti :<port> -sTCP:LISTEN`. Returns nil when lsof is unavailable,
    /// the port isn't held, or the output can't be parsed.
    func findOwnerPIDSync() -> pid_t? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-ti", ":\(port)", "-sTCP:LISTEN"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do { try proc.run() } catch { return nil }

        let deadline = Date().addingTimeInterval(2)
        while proc.isRunning && Date() < deadline { usleep(50_000) }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? ""
        let line = text.split(separator: "\n").first.map(String.init) ?? ""
        return pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Does an mlx-lm-family server hold this port? Single-shot, synchronous.
    func isOptiqOnPortSync() -> Bool {
        guard let healthURL else { return false }
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = healthTimeout
        req.httpMethod = "GET"

        let semaphore = DispatchSemaphore(value: 0)
        let result = SendableBox(false)
        URLSession.shared.dataTask(with: req) { _, response, _ in
            if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                result.value = true
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + .milliseconds(Int((healthTimeout + 1) * 1000)))
        return result.value
    }

    /// Full conflict description for the alert the menubar presents.
    func describeConflict() -> PortConflict {
        let pid = findOwnerPIDSync()
        return PortConflict(
            pid: pid,
            isOptiqLike: isOptiqOnPortSync(),
            ownerCommand: pid.flatMap { ProcessSpawn.commandLine(for: $0) }
        )
    }

    // MARK: - Async probes (used by the supervision loop)

    func probeHealth() async -> HealthProbeResult {
        let started = Date()
        guard let url = healthURL else {
            return HealthProbeResult(
                ok: false,
                url: "http://\(host):\(port)/health",
                latencyMs: 0,
                statusCode: nil,
                errorDescription: malformedAddressDescription
            )
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = healthTimeout
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (_, response) = try await URLSession.shared.data(for: req)
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            return HealthProbeResult(
                ok: statusCode == 200,
                url: url.absoluteString,
                latencyMs: Self.latencyMs(since: started),
                statusCode: statusCode,
                errorDescription: nil
            )
        } catch {
            return HealthProbeResult(
                ok: false,
                url: url.absoluteString,
                latencyMs: Self.latencyMs(since: started),
                statusCode: nil,
                errorDescription: String(describing: error)
            )
        }
    }

    // MARK: - Kill external owner

    /// SIGTERM, wait up to `timeout`, then SIGKILL. True once the PID is gone.
    @discardableResult
    func killExternal(_ pid: pid_t, timeout: TimeInterval = 5) async -> Bool {
        await ProcessSpawn.terminate(pid, timeout: timeout)
    }

    private static func latencyMs(since started: Date) -> Int {
        max(0, Int(Date().timeIntervalSince(started) * 1000))
    }
}

// MARK: - Concurrency-safe scratch box for sync URLSession bridging.

private final class SendableBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

// MARK: - fd_set helpers (the stdlib doesn't expose FD_ZERO/FD_SET portably)

private func fdZero(_ set: inout fd_set) {
    set = fd_set()
}

private func fdSet(_ fd: Int32, _ set: inout fd_set) {
    let intOffset = Int(fd / 32)
    let bitOffset = fd % 32
    let mask: Int32 = 1 << bitOffset
    withUnsafeMutablePointer(to: &set.fds_bits) { ptr in
        ptr.withMemoryRebound(to: Int32.self, capacity: 32) { arr in
            arr[intOffset] |= mask
        }
    }
}
