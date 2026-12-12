// SPDX-License-Identifier: Apache-2.0
//
// The supervising helper, against real processes (tiny shell scripts). Runs
// as its own class in Scripts/test.sh, under a hard time limit (R29).
//
// mlx-bar is played by a stand-in process the tests can kill, so "mlx-bar
// crashed" can be tested without crashing the test runner.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class SupervisorTests: XCTestCase {
    var runDir: URL!

    override func setUpWithError() throws {
        runDir = try EngineTestSupport.tempDir("run").appendingPathComponent("run", isDirectory: true)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: EngineTestSupport.helperExecutable.path),
                      "the MLXBar executable must be built beside the tests")
    }

    func supervisor(_ parent: ProcessIdentity = .current) -> Supervisor {
        Supervisor(helperExecutable: EngineTestSupport.helperExecutable, runDir: runDir, parent: parent)
    }

    func sh(_ script: String, timeLimit: Int? = nil, env: [String: String] = [:]) -> SupervisedCommand {
        var e = ["PATH": "/usr/bin:/bin"]
        for (k, v) in env { e[k] = v }
        return SupervisedCommand(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                 environment: e, timeLimit: timeLimit, label: "test")
    }

    var records: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: runDir.path)) ?? []).filter { $0.hasPrefix("supervised-") }
    }

    // MARK: -

    func testRunsTheCommandPassesOutputAndStatus() async throws {
        let result = try await supervisor().run(sh("echo one; echo two >&2; exit 7"))
        XCTAssertEqual(result.exit, .exited(7))
        XCTAssertEqual(Set(result.tail), ["one", "two"])
        XCTAssertTrue(records.isEmpty, "the record goes once the group is gone")
    }

    /// R2: the record is owner-only in an owner-only folder, and holds only
    /// identities: no key, no arguments, no environment.
    func testRecordIsOwnerOnlyAndHoldsNoSecrets() async throws {
        let secret = "sk-mlxbar-" + String(repeating: "f", count: 48)
        let token = EngineTestSupport.uniqueSleep()
        var cmd = sh("sleep \(token)", env: ["OPTIQ_API_KEY": secret])
        cmd.engine = .optiq
        cmd.engineVersion = "0.8.2"
        let p = try supervisor().start(cmd)
        XCTAssertTrue(EngineTestSupport.waitFor { self.records.count == 1 && !(EngineTestSupport.pids(matching: "^sleep \(token)$").isEmpty) })
        let url = runDir.appendingPathComponent(try XCTUnwrap(records.first))
        XCTAssertTrue(EngineTestSupport.waitFor { ((try? String(contentsOf: url, encoding: .utf8)) ?? "").contains("child") })
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains(secret))
        XCTAssertFalse(text.contains(token), "no argument list in the record")
        let record = try JSONDecoder().decode(SupervisorRecord.self, from: Data(text.utf8))
        XCTAssertEqual(record.engine, .optiq)
        XCTAssertEqual(record.engineVersion, "0.8.2")
        XCTAssertEqual(record.parent, .current)
        XCTAssertNotNil(record.child)
        let fileMode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: runDir.path)[.posixPermissions] as? Int
        XCTAssertEqual(fileMode, 0o600)
        XCTAssertEqual(dirMode, 0o700)
        // ps shows the helper's arguments: the key mustn't be among them.
        XCTAssertTrue(EngineTestSupport.pids(matching: secret).isEmpty)
        p.stop()
        do { let got = await p.waitForExit(); XCTAssertEqual(got, .stoppedOnRequest) }
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$"))
        XCTAssertTrue(records.isEmpty)
    }

    /// R11: a helper launch never creates an app. The app's path would take
    /// the single-instance lock in its data folder and never exit.
    func testHelperNeverStartsTheApp() async throws {
        let data = try EngineTestSupport.tempDir("helper-data")
        let result = try await supervisor().run(sh("sleep 1; echo done", env: ["MLXBAR_DATA_DIR": data.path]))
        XCTAssertEqual(result.exit, .exited(0))
        XCTAssertEqual(result.tail, ["done"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: data.path), [], "no lock, no run/, no config")
    }

    func testTimeLimitStopsTheWholeGroup() async throws {
        let token = EngineTestSupport.uniqueSleep()
        let start = Date()
        let result = try await supervisor().run(sh("sleep \(token) & sleep \(token)", timeLimit: 1))
        XCTAssertEqual(result.exit, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 2))
    }

    /// SIGTERM, the grace period, then SIGKILL for a process that ignores it.
    func testStopEscalatesToSIGKILL() async throws {
        let token = EngineTestSupport.uniqueSleep()
        let p = try supervisor().start(sh("trap '' TERM; sleep \(token) & trap '' TERM; wait; sleep \(token)"), helperOptions: ["--grace", "1"])
        XCTAssertTrue(EngineTestSupport.waitFor { !EngineTestSupport.pids(matching: "^sleep \(token)$").isEmpty })
        let start = Date()
        p.stop()
        do { let got = await p.waitForExit(); XCTAssertEqual(got, .stoppedOnRequest) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 2))
    }

    /// The leader exits first; what it left in its group is still stopped.
    func testLeaderThatExitsBeforeItsChild() async throws {
        let token = EngineTestSupport.uniqueSleep()
        let result = try await supervisor().run(sh("sleep \(token) & echo started; exit 0"))
        XCTAssertEqual(result.exit, .exited(0))
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 2), "the orphan was left running")
        XCTAssertTrue(records.isEmpty)
    }

    /// mlx-bar killed outright: everything it started stops.
    func testParentKilledStopsEverything() async throws {
        let standIn = try EngineTestSupport.StandIn()
        let token = EngineTestSupport.uniqueSleep()
        let p = try supervisor(standIn.identity).start(sh("sleep \(token) & sleep \(token)"))
        XCTAssertTrue(EngineTestSupport.waitFor { EngineTestSupport.pids(matching: "^sleep \(token)$").count == 2 })
        standIn.kill()
        do { let got = await p.waitForExit(); XCTAssertEqual(got, .parentGone) }
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 2))
        XCTAssertTrue(records.isEmpty)
    }

    /// mlx-bar killed during the handshake: nothing is started at all.
    func testParentKilledDuringHandshakeStartsNothing() async throws {
        let standIn = try EngineTestSupport.StandIn()
        let flag = runDir.deletingLastPathComponent().appendingPathComponent("started")
        let p = try supervisor(standIn.identity).start(sh("touch '\(flag.path)'"), helperOptions: ["--handshake-delay-ms", "1500"])
        usleep(300_000)
        standIn.kill()
        do { let got = await p.waitForExit(); XCTAssertEqual(got, .parentGone) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: flag.path))
        XCTAssertTrue(records.isEmpty)
    }

    func testParentAlreadyGoneStartsNothing() async throws {
        let standIn = try EngineTestSupport.StandIn()
        let id = standIn.identity!
        standIn.kill()
        let flag = runDir.deletingLastPathComponent().appendingPathComponent("started")
        let result = try await supervisor(id).run(sh("touch '\(flag.path)'"))
        XCTAssertEqual(result.exit, .parentGone)
        XCTAssertFalse(FileManager.default.fileExists(atPath: flag.path))
    }

    /// mlx-bar killed while the helper is already stopping a stubborn process.
    func testParentKilledWhileStopping() async throws {
        let standIn = try EngineTestSupport.StandIn()
        let token = EngineTestSupport.uniqueSleep()
        let p = try supervisor(standIn.identity).start(sh("trap '' TERM; sleep \(token)"), helperOptions: ["--grace", "2"])
        XCTAssertTrue(EngineTestSupport.waitFor { !EngineTestSupport.pids(matching: "^sleep \(token)$").isEmpty })
        p.stop()
        usleep(300_000)
        standIn.kill()
        _ = await p.waitForExit()
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 4))
    }

    /// The helper itself dies: the next launch's sweep finds the group by its
    /// record and stops it.
    func testSweepStopsADeadHelpersGroup() async throws {
        let standIn = try EngineTestSupport.StandIn()
        let token = EngineTestSupport.uniqueSleep()
        let p = try supervisor(standIn.identity).start(sh("sleep \(token) & sleep \(token)"))
        XCTAssertTrue(EngineTestSupport.waitFor { EngineTestSupport.pids(matching: "^sleep \(token)$").count == 2 })
        XCTAssertTrue(EngineTestSupport.waitFor {
            SupervisorRecordStore.all(runDir: self.runDir).first?.child != nil
        })
        kill(p.helperPID, SIGKILL)
        _ = await p.waitForExit()
        standIn.kill()
        XCTAssertEqual(EngineTestSupport.pids(matching: "^sleep \(token)$").count, 2, "the group outlived its helper")
        XCTAssertEqual(records.count, 1)

        let report = SupervisorSweep.sweep(runDir: runDir, grace: 2)
        XCTAssertEqual(report.cleared, ["test"])
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 2))
        XCTAssertTrue(records.isEmpty)
    }

    /// The sweep leaves a live mlx-bar's processes alone, and sets a corrupt
    /// record aside rather than deleting it (R20).
    func testSweepLeavesLiveParentsAndSetsAsideCorruptRecords() async throws {
        let token = EngineTestSupport.uniqueSleep()
        let p = try supervisor().start(sh("sleep \(token)"))
        XCTAssertTrue(EngineTestSupport.waitFor { self.records.count == 1 })
        try "{broken".write(to: runDir.appendingPathComponent("supervised-bad.json"), atomically: true, encoding: .utf8)
        let report = SupervisorSweep.sweep(runDir: runDir, grace: 1)
        XCTAssertEqual(report.live, ["test"])
        XCTAssertFalse(EngineTestSupport.pids(matching: "^sleep \(token)$").isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: runDir.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("supervised-bad.corrupt-") }, "\(names)")
        p.stop()
        _ = await p.waitForExit()
    }

    /// A recorded pid that now names another process is never signalled.
    func testSweepIgnoresAReusedPid() throws {
        let other = try EngineTestSupport.StandIn()   // plays the unrelated process
        let fake = SupervisorRecord(
            id: "reused", label: "reused", engine: nil, engineVersion: nil,
            helper: ProcessIdentity(pid: 999_999, startMicros: 1),
            parent: ProcessIdentity(pid: 999_998, startMicros: 1),
            child: ProcessIdentity(pid: other.identity.pid, startMicros: other.identity.startMicros - 1))
        try SupervisorRecordStore.write(fake, runDir: runDir)
        let report = SupervisorSweep.sweep(runDir: runDir, grace: 1)
        XCTAssertEqual(report.cleared, ["reused"])
        XCTAssertTrue(other.process.isRunning, "an unrelated process with a reused pid was signalled")
        other.kill()
    }

    func testCancellingTheTaskStopsTheProcess() async throws {
        let token = EngineTestSupport.uniqueSleep()
        let sup = supervisor()
        let task = Task { try await sup.run(self.sh("sleep \(token)")) }
        XCTAssertTrue(EngineTestSupport.waitFor { !EngineTestSupport.pids(matching: "^sleep \(token)$").isEmpty })
        task.cancel()
        let result = try await task.value
        XCTAssertEqual(result.exit, .stoppedOnRequest)
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 2))
    }

    // MARK: Consultation 7 (plan §7.5)

    /// 20. A member that starts another process while it stops (here, from
    /// its TERM trap) doesn't leave that process behind: the sweep reads the
    /// group again before calling it stopped.
    func testTheSweepCatchesAProcessStartedWhileStopping() async throws {
        let standIn = try EngineTestSupport.StandIn()
        let late = EngineTestSupport.uniqueSleep()
        let p = try supervisor(standIn.identity).start(sh("trap 'sleep \(late) & exit 0' TERM; while :; do sleep 0.1; done"))
        XCTAssertTrue(EngineTestSupport.waitFor {
            SupervisorRecordStore.all(runDir: self.runDir).first?.child != nil
        })
        kill(p.helperPID, SIGKILL)
        _ = await p.waitForExit()
        standIn.kill()

        let report = SupervisorSweep.sweep(runDir: runDir, grace: 2)
        XCTAssertEqual(report.cleared, ["test"])
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(late)$", timeout: 3), "a process started while stopping was left running")
    }

    /// 12 (R21). Stopping everything asks every helper at once, so two
    /// stubborn processes take about one grace period, not two.
    func testStopAllStopsHelpersTogether() async throws {
        let a = EngineTestSupport.uniqueSleep(), b = EngineTestSupport.uniqueSleep()
        _ = try supervisor().start(sh("trap '' TERM; sleep \(a)"), helperOptions: ["--grace", "2"])
        _ = try supervisor().start(sh("trap '' TERM; sleep \(b)"), helperOptions: ["--grace", "2"])
        XCTAssertTrue(EngineTestSupport.waitFor { EngineTestSupport.pids(matching: "^sleep (\(a)|\(b))$").count == 2 })
        XCTAssertTrue(EngineTestSupport.waitFor { SupervisorRecordStore.all(runDir: self.runDir).allSatisfy { $0.child != nil } })

        let start = Date()
        let report = SupervisorSweep.stopAll(runDir: runDir, grace: 2)
        let took = Date().timeIntervalSince(start)
        XCTAssertEqual(report.cleared.count, 2, "\(report)")
        XCTAssertLessThan(took, 3.5, "the helpers were stopped one after the other (\(took) s)")
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep (\(a)|\(b))$", timeout: 3))
    }

    /// 18 (R9). A process's log is rotated past its cap while it runs, not
    /// only when it starts: one earlier file is kept, and the current one
    /// stays under the cap.
    func testALogIsRotatedWhileItsProcessRuns() async throws {
        let log = try EngineTestSupport.tempDir("logs").appendingPathComponent("busy.log")
        var command = sh("i=0; while [ $i -lt 90 ]; do head -c 100000 /dev/zero | tr '\\0' 'a'; echo; i=$((i+1)); done")
        command.logFile = log
        let p = try supervisor().start(command)
        for await _ in p.lines {}
        _ = await p.waitForExit()
        let size = { (url: URL) -> Int64 in
            ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        let previous = log.deletingPathExtension().appendingPathExtension("1.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: previous.path), "the log was never rotated")
        XCTAssertLessThanOrEqual(size(log), SupervisedProcess.logLimitBytes)
        XCTAssertGreaterThan(size(log) + size(previous), 8_500_000)
    }
}
