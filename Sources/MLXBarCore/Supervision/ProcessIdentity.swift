// SPDX-License-Identifier: Apache-2.0
//
// A process named by its ID *and* its start time.
//
// Process IDs get reused. A run record that held only an ID could, after a
// crash and a reboot-free week, name some unrelated process, and the sweep
// would then stop it. The start time, read from the kernel, is what makes
// the pair unique: a reused ID always has a later start time.

import Darwin
import Foundation

public struct ProcessIdentity: Codable, Sendable, Hashable, CustomStringConvertible {
    public let pid: Int32
    /// Microseconds since 1970, as the kernel records the process's start.
    public let startMicros: UInt64

    public init(pid: Int32, startMicros: UInt64) {
        self.pid = pid
        self.startMicros = startMicros
    }

    /// The identity of a running process, or nil when no such process exists
    /// (or it's a zombie the kernel no longer describes).
    public static func of(pid: Int32) -> ProcessIdentity? {
        guard pid > 0, let info = bsdInfo(pid) else { return nil }
        let micros = UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec)
        return ProcessIdentity(pid: pid, startMicros: micros)
    }

    /// This process.
    public static var current: ProcessIdentity {
        // Can't fail for ourselves.
        of(pid: getpid()) ?? ProcessIdentity(pid: getpid(), startMicros: 0)
    }

    /// True while the very process this identity names is running.
    public var isAlive: Bool {
        ProcessIdentity.of(pid: pid)?.startMicros == startMicros
    }

    public var description: String { "pid \(pid)" }

    // MARK: - Kernel lookups

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return got == size ? info : nil
    }

    /// Every process in a process group, by ID.
    public static func members(ofGroup pgid: Int32) -> [Int32] {
        guard pgid > 1 else { return [] }
        var capacity = 64
        while true {
            var pids = [Int32](repeating: 0, count: capacity)
            let bytes = pids.withUnsafeMutableBytes { buf in
                proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), buf.baseAddress, Int32(buf.count))
            }
            guard bytes > 0 else { return [] }
            let count = Int(bytes) / MemoryLayout<Int32>.stride
            if count < capacity { return pids.prefix(count).filter { $0 > 0 } }
            capacity *= 4
        }
    }

    /// True while any process is left in the group. A zombie leader the
    /// caller hasn't reaped yet still counts, so reap first.
    public static func groupExists(_ pgid: Int32) -> Bool {
        guard pgid > 1 else { return false }
        if kill(-pgid, 0) == 0 { return true }
        return errno == EPERM
    }
}
