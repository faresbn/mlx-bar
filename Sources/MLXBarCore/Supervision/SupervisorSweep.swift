// SPDX-License-Identifier: Apache-2.0
//
// The launch sweep: stops whatever a dead helper left running (plan §5).
//
// A helper normally deletes its record after its group is gone. A record
// still in `run/` at launch means a helper died, or is still finishing a
// stop. For each one whose mlx-bar is gone:
//   • a helper still alive is asked to stop (SIGTERM), and given time;
//   • then the recorded group is stopped directly: SIGTERM, 10 seconds,
//     SIGKILL, until it's empty.
//
// The group is found by the record's identities, never by port. Its id is
// the supervised process's pid, and the kernel never hands that pid to a new
// process while the group still exists. So:
//   • the recorded process alive, same start time: it's ours;
//   • a process with that pid but another start time: the old group is gone
//     and the id belongs to someone else, so nothing is touched;
//   • no such process: whatever is left in the group is the remainder of
//     ours (its leader exited first). Only processes of this user that
//     started after the leader are stopped.
//
// `stopAll` is the same for "Move all mlx-bar data to the Trash": it also
// stops this mlx-bar's own helpers.

import Darwin
import Foundation

public struct SupervisorSweepReport: Sendable, Equatable {
    /// Records whose processes were stopped (or were already gone).
    public var cleared: [String] = []
    /// Records left because their processes wouldn't stop.
    public var stuck: [String] = []
    /// Records of a live mlx-bar, left alone.
    public var live: [String] = []
}

public enum SupervisorSweep {
    /// At launch, before anything new starts.
    @discardableResult
    public static func sweep(runDir: URL = AppPaths.runDir, grace: TimeInterval = 10) -> SupervisorSweepReport {
        var report = SupervisorSweepReport()
        for record in SupervisorRecordStore.all(runDir: runDir) {
            if record.parent.isAlive {
                report.live.append(record.label)
                continue
            }
            if stop(record, grace: grace) {
                SupervisorRecordStore.remove(id: record.id, runDir: runDir)
                report.cleared.append(record.label)
            } else {
                report.stuck.append(record.label)
            }
        }
        return report
    }

    /// Every supervised process, this mlx-bar's included.
    @discardableResult
    public static func stopAll(runDir: URL = AppPaths.runDir, grace: TimeInterval = 10) -> SupervisorSweepReport {
        var report = SupervisorSweepReport()
        let records = SupervisorRecordStore.all(runDir: runDir)
        // Every live helper is asked at once, so their stops overlap rather
        // than add up (R21, consultation 7); each is then waited for below.
        for record in records where record.helper.isAlive { kill(record.helper.pid, SIGTERM) }
        for record in records {
            if stop(record, grace: grace) {
                SupervisorRecordStore.remove(id: record.id, runDir: runDir)
                report.cleared.append(record.label)
            } else {
                report.stuck.append(record.label)
            }
        }
        return report
    }

    /// The engines whose processes a record names, for diagnostics.
    public static func liveEngineRecords(runDir: URL = AppPaths.runDir) -> [SupervisorRecord] {
        SupervisorRecordStore.all(runDir: runDir).filter { $0.engine != nil && $0.helper.isAlive }
    }

    // MARK: -

    static func stop(_ record: SupervisorRecord, grace: TimeInterval) -> Bool {
        // A live helper stops its own group; ask it, and wait.
        if record.helper.isAlive {
            kill(record.helper.pid, SIGTERM)
            let deadline = Date().addingTimeInterval(grace + 5)
            while Date() < deadline, record.helper.isAlive { usleep(50_000) }
            if record.helper.isAlive, let me = ProcessIdentity.of(pid: record.helper.pid), me == record.helper {
                kill(record.helper.pid, SIGKILL)
            }
        }
        guard let child = record.child else { return true }
        return stopGroup(leader: child, grace: grace)
    }

    /// The members of the leader's group that are certainly ours.
    static func ours(leader: ProcessIdentity) -> [ProcessIdentity] {
        if let holder = ProcessIdentity.of(pid: leader.pid), holder.startMicros != leader.startMicros {
            return []   // the id was reused: not our group any more
        }
        let uid = getuid()
        return ProcessIdentity.members(ofGroup: leader.pid).compactMap { pid in
            guard let info = ProcessIdentity.bsdInfo(pid), info.pbi_uid == uid,
                  let id = ProcessIdentity.of(pid: pid), id.startMicros >= leader.startMicros else { return nil }
            return id
        }
    }

    static func stopGroup(leader: ProcessIdentity, grace: TimeInterval) -> Bool {
        var members = ours(leader: leader)
        if members.isEmpty { return true }
        for m in members { kill(m.pid, SIGTERM) }
        let soft = Date().addingTimeInterval(grace)
        while Date() < soft {
            // The group is read again each time: a member may have started
            // another process while stopping (consultation 7).
            let now = ours(leader: leader)
            for m in now where !members.contains(m) { kill(m.pid, SIGTERM) }
            members = now
            if members.isEmpty { return true }
            usleep(50_000)
        }
        let hard = Date().addingTimeInterval(30)
        while Date() < hard {
            members = ours(leader: leader)
            if members.isEmpty { return true }
            for m in members { kill(m.pid, SIGKILL) }
            usleep(100_000)
        }
        return ours(leader: leader).isEmpty
    }
}
