// SPDX-License-Identifier: Apache-2.0
//
// optiq under mlx-bar (plan §5, M3), against the fake optiq: the key, the
// private port, the start-up wait, and what an engine leaves behind. Starts
// processes, so it runs as its own class in Scripts/test.sh.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class ServingEngineTests: XCTestCase {
    var world: FakeOptiqWorld!

    override func setUpWithError() throws {
        world = try FakeOptiqWorld()
    }

    override func tearDown() async throws {
        let gone = await ServingTestSupport.waitFor(15) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake engine outlived its test")
    }

    private func start(_ engine: OptiqEngine, _ m: ServableModel) async throws {
        try await engine.start(model: m.facts, override: .empty, contextCap: 8192, sizeBytes: m.sizeBytes)
    }

    private func post(_ base: URL, _ path: String, token: String?) async -> Int? {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (_, response) = try? await ServingTestSupport.session.data(for: req) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }

    /// R2: the key reaches the engine only through its environment: never
    /// its command line, a run record or a log. run/ is 0700 and its records
    /// 0600. And the engine refuses anyone without the key.
    func testTheKeyStaysInTheEnvironment() async throws {
        let m = try world.model()
        let engine = world.engine()
        try await start(engine, m)
        let baseURL = await engine.baseURL
        let base = try XCTUnwrap(baseURL)
        XCTAssertEqual(base.host, "127.0.0.1")

        let right = await post(base, "v1/__probe", token: world.key.value)
        let wrong = await post(base, "v1/__probe", token: "not-the-key")
        let missing = await post(base, "v1/__probe", token: nil)
        XCTAssertEqual(right, 404)
        XCTAssertEqual(wrong, 401)
        XCTAssertEqual(missing, 401)

        let record = try XCTUnwrap(SupervisorRecordStore.all(runDir: world.runDir).first)
        let child = try XCTUnwrap(record.child)
        let argv = ServingTestSupport.commandLine(of: child.pid)
        XCTAssertTrue(argv.contains("--single-model"), "not the engine's command line: \(argv)")
        XCTAssertFalse(argv.contains(world.key.value))
        XCTAssertTrue(EngineTestSupport.pids(matching: world.key.value).isEmpty, "the key is in some process's arguments")

        let fm = FileManager.default
        XCTAssertEqual(try fm.attributesOfItem(atPath: world.runDir.path)[.posixPermissions] as? Int, 0o700)
        for name in try fm.contentsOfDirectory(atPath: world.runDir.path) {
            let url = world.runDir.appendingPathComponent(name)
            XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600, name)
            XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(world.key.value), name)
        }
        await engine.stop()
        XCTAssertFalse(world.logText.isEmpty, "the engine's output should have been logged")
        XCTAssertFalse(world.logText.contains(world.key.value), "the key is in a log")
        let records = SupervisorRecordStore.all(runDir: world.runDir)
        XCTAssertTrue(records.isEmpty)
        let gone = await ServingTestSupport.waitFor(5) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone)
    }

    /// R14: the start-up wait is 60 s plus 10 per GB; past it, an engine that
    /// never becomes healthy is stopped, with its last lines.
    func testANeverHealthyEngineIsStoppedOnTime() async throws {
        XCTAssertEqual(OptiqEngine.startupLimit(sizeBytes: 0), .seconds(60))
        XCTAssertEqual(OptiqEngine.startupLimit(sizeBytes: 5_000_000_000), .seconds(110))
        XCTAssertEqual(OptiqEngine.startupLimit(sizeBytes: 5_100_000_000), .seconds(111))

        let m = try world.model("neverhealthy")
        let engine = world.engine(startupLimit: .seconds(2))
        let begin = ContinuousClock.now
        do {
            try await start(engine, m)
            XCTFail("a never-healthy engine was accepted")
        } catch let error as OptiqEngineError {
            guard case .neverHealthy(let seconds, let lines) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(seconds, 2)
            XCTAssertTrue(lines.contains("fake optiq serving"), "the last lines are shown: \(lines)")
        }
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(15))
        let gone = await ServingTestSupport.waitFor(5) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone, "the never-healthy engine was left running")
        let running = await engine.isRunning
        XCTAssertFalse(running)
    }

    /// R12, the private port: taken between choosing it and starting, optiq
    /// fails to bind and mlx-bar starts again on another.
    func testATakenPrivatePortStartsAgainOnAnother() async throws {
        let held = try XCTUnwrap(ServingTestSupport.holdPort("127.0.0.1"))
        defer { close(held.fd) }
        let calls = Box(0)
        let engine = world.engine(choosePort: {
            calls.value += 1
            return calls.value == 1 ? held.port : OptiqEngine.freePort()
        })
        let m = try world.model()
        try await start(engine, m)
        let status = await engine.status
        XCTAssertNotNil(status.port)
        XCTAssertNotEqual(status.port, held.port)
        XCTAssertEqual(calls.value, 2)
        await engine.stop()
    }

    /// Both ports taken: the error says so, with optiq's own line.
    func testWhenEveryPortIsTakenTheErrorSaysSo() async throws {
        let held = try XCTUnwrap(ServingTestSupport.holdPort("127.0.0.1"))
        defer { close(held.fd) }
        let engine = world.engine(choosePort: { held.port })
        do {
            try await start(engine, try world.model())
            XCTFail("started on a taken port")
        } catch let error as OptiqEngineError {
            guard case .failedToStart(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("address already in use"), why)
        }
    }

    /// optiq exits with status 3 when generation dies: mlx-bar records why,
    /// doesn't restart it, and the next start works.
    func testExitStatus3IsRecordedAndNotRestarted() async throws {
        let m = try world.model("exit3")
        let engine = world.engine()
        try await start(engine, m)
        let baseURL = await engine.baseURL
        let base = try XCTUnwrap(baseURL)
        var req = URLRequest(url: base.appendingPathComponent("v1/chat/completions"))
        req.httpMethod = "POST"
        req.httpBody = RunningDoor.chatBody(m.id, stream: true)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(world.key.value)", forHTTPHeaderField: "Authorization")
        _ = try? await ServingTestSupport.session.data(for: req)

        let recorded = await ServingTestSupport.waitFor(10) { await engine.status.lastExit != nil }
        XCTAssertTrue(recorded)
        let status = await engine.status
        XCTAssertEqual(status.lastExit, "Generation died in optiq (exit status 3).")
        XCTAssertNil(status.modelID)
        let resident = await engine.residentModelID
        XCTAssertNil(resident)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(world.events("start").count, 1, "optiq was restarted on its own")

        try await start(engine, m)
        let again = await engine.status
        XCTAssertNil(again.lastExit, "a healthy start clears the last exit")
        await engine.stop()
    }

    /// R21 with the one engine M3 runs: stopping everything leaves no
    /// process and no run record.
    func testStopEverythingLeavesNothingRunning() async throws {
        let m = try world.model()
        let c = world.core(models: [m])
        let s = try await c.core.acquire(modelID: m.id)
        await c.core.release(s)
        XCTAssertFalse(world.enginePIDs.isEmpty)
        await c.core.stopEverything()
        XCTAssertTrue(world.enginePIDs.isEmpty)
        XCTAssertTrue(SupervisorRecordStore.all(runDir: world.runDir).isEmpty)
        let resident = await c.core.snapshot.resident
        XCTAssertTrue(resident.isEmpty)
    }
}
