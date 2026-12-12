// SPDX-License-Identifier: Apache-2.0
//
// One mlx-bar at a time (plan §11, R10).
//
// Two copies, say a new build and an old one, would fight over port 8000 and
// the engines. The first copy holds an exclusive `flock` on `run/mlx-bar.lock`
// for as long as it runs. The kernel drops the lock when the process exits,
// however it exits, so a crash never leaves a stale lock behind.
//
// A second copy that can't take the lock asks the first one, by distributed
// notification, to bring itself forward, and quits.

import Foundation

public final class SingleInstanceLock: Sendable {
    /// Posted by a second copy; the running copy shows its window.
    public static let showNotification = Notification.Name("io.github.faresbn.mlx-bar.show")

    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { close(fd) }

    /// The lock, or nil when another process (or another open of the same file
    /// in this process) already holds it.
    public static func acquire(at url: URL = AppPaths.runDir.appendingPathComponent("mlx-bar.lock")) -> SingleInstanceLock? {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        return SingleInstanceLock(fd: fd)
    }
}
