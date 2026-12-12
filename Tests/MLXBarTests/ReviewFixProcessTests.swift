// SPDX-License-Identifier: Apache-2.0
//
// Regression tests for the fixes from the whole-code review (plan §7.5,
// revlog consultation 7). Each test fails without its fix. Starts processes,
// so it runs as its own class in Scripts/test.sh.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class ReviewFixProcessTests: XCTestCase {
    var world: FakeOmlxWorld!
    var doors: [RunningDoor] = []
    var cores: [ServingCore] = []
    var engines: [OmlxEngine] = []

    override func setUpWithError() throws {
        world = try FakeOmlxWorld()
    }

    override func tearDown() async throws {
        for d in doors { await d.stop() }
        for c in cores { await c.stopEverything() }
        for e in engines { await e.stop() }
        let gone = await ServingTestSupport.waitFor(15) { self.world.allEnginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake engine outlived its test")
    }

    private func open(_ models: [ServableModel], limits: UpstreamCall.Limits? = nil,
                      apple: AppleBridge? = nil) async throws -> (RunningDoor, FakeOmlxWorld.Core) {
        let c = world.core(models: models, apple: apple)
        cores.append(c.core)
        let door = try await RunningDoor.start(c.core, logsDir: world.logs, limits: limits.map { l in { _ in l } })
        doors.append(door)
        return (door, c)
    }

    private let shortLimits = UpstreamCall.Limits(firstData: .seconds(3), betweenData: .seconds(2))

    // MARK: Group A — security and stalls

    /// 1 (R2). oMLX's first start on a fresh home saves its settings with
    /// mlx-bar's key in them; the key is cleared as soon as oMLX is healthy,
    /// its new secret is kept, and the next start saves nothing. Keep-alives
    /// are set to SSE comments.
    func testTheKeyOmlxSavesOnItsFirstStartIsCleared() async throws {
        _ = try world.model()
        let url = world.home.appendingPathComponent("settings.json")
        try? FileManager.default.removeItem(at: url)
        let omlx = world.engine(startupLimit: .seconds(30))
        engines.append(omlx)
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)

        XCTAssertEqual(world.events("first-start-save").count, 1, "the fake didn't save as real oMLX does")
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(world.key.value), "the key stayed on disk")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((saved["auth"] as? [String: Any])?["secret_key"] as? String, "fake-secret", "oMLX's secret was lost")
        XCTAssertEqual(world.starts.last?["keepalive_mode"] as? String, "comment")

        await omlx.stop()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
        XCTAssertEqual(world.events("first-start-save").count, 1, "a second start saved the key again")
    }

    /// 9 (R15). A non-streaming answer that stalls behind oMLX's keep-alive
    /// spaces still fails within the limit, and oMLX is stopped.
    func testANonStreamingStallBehindKeepAlivesStopsOmlx() async throws {
        let m = try world.model()
        let (door, c) = try await open([m], limits: shortLimits)
        _ = try await door.chat(m.id, stream: false)          // oMLX up, model loaded
        try world.behave(["stall": true])
        let start = ContinuousClock.now
        let chat = try await door.chat(m.id, stream: false)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15), "the keep-alives hid the stall")
        XCTAssertEqual(chat.status, 504, chat.text)
        let stopped = await ServingTestSupport.waitFor(15) { await !c.omlx.isRunning }
        XCTAssertTrue(stopped, "the stalled oMLX was left running")
    }

    /// 11 (R15). A client that leaves mid-answer while oMLX stalls (behind
    /// its keep-alive comments) doesn't hide the stall: oMLX is still
    /// stopped once the stall limit passes.
    func testAClientLeavingDuringAStallStillStopsOmlx() async throws {
        let m = try world.model()
        let (door, c) = try await open([m], limits: shortLimits)
        _ = try await door.chat(m.id, stream: false)
        try world.behave(["stall": true])
        let got = Box(0)
        let reader = Task {
            let (bytes, _) = try await ServingTestSupport.session.bytes(for: door.request(
                "v1/chat/completions", body: RunningDoor.chatBody(m.id, stream: true)))
            for try await _ in bytes { got.value += 1 }
        }
        let flowing = await ServingTestSupport.waitFor(10) { got.value > 0 }
        XCTAssertTrue(flowing)
        reader.cancel()
        _ = await reader.result

        let stopped = await ServingTestSupport.waitFor(20) { await !c.omlx.isRunning }
        XCTAssertTrue(stopped, "a stall after the client left didn't stop oMLX")
        let notice = await c.core.snapshot.lastNotice ?? ""
        XCTAssertTrue(notice.contains("stopped answering"), notice)
    }

    /// 10. A client that leaves while Apple's model is still answering
    /// cancels the answer; the lease isn't handed on while it runs.
    func testAClientLeavingEndsApplesAnswer() async throws {
        let stub = StubAppleBackend()
        await stub.setHold(true)
        let (door, _) = try await open([], apple: AppleBridge(makeBackend: { stub }))
        var request = door.request("v1/chat/completions", body: RunningDoor.chatBody(ServingCore.appleID, stream: false))
        request.timeoutInterval = 1
        _ = try? await ServingTestSupport.session.data(for: request)   // gives up after a second

        let ended = await ServingTestSupport.waitFor(10) { await stub.heldCancelled == 1 }
        XCTAssertTrue(ended, "Apple's answer kept running after its client left")

        // The lease is free again: a normal answer goes through.
        await stub.setHold(false)
        let next = try await door.chat(ServingCore.appleID, stream: false)
        XCTAssertEqual(next.status, 200, next.text)
    }

    /// 3 (R3). A model whose permission is withdrawn while it waits behind
    /// another answer isn't loaded when its turn comes.
    func testAPermissionWithdrawnWhileQueuedStopsTheLoad() async throws {
        let a = try world.optiq.model(params: ["chunk_delay": 0.05, "pieces": 40])   // about 2 s
        let b = try world.optiq.model()
        let (door, c) = try await open([a, b])
        let first = Task { try await door.chat(a.id, stream: true) }
        let busy = await ServingTestSupport.waitFor(10) { await c.core.snapshot.resident.contains { $0.id == a.id } }
        XCTAssertTrue(busy)
        let queued = Task { try await door.chat(b.id, stream: false) }
        try await Task.sleep(for: .milliseconds(300))

        c.models.value = [a, ServableModel(id: b.id, facts: b.facts, sizeBytes: b.sizeBytes, vision: b.vision,
                                           canLoad: false, loadBlockers: ["It contains code you haven't allowed."],
                                           engine: b.engine, created: b.created, category: b.category, omlxID: b.omlxID)]
        _ = try await first.value
        let refused = try await queued.value
        XCTAssertEqual(refused.status, 400, refused.text)
        XCTAssertTrue(refused.text.contains("allowed"), refused.text)
        let resident = await c.core.snapshot.resident.map(\.id)
        XCTAssertFalse(resident.contains(b.id), "the withdrawn model was loaded")
        // The model optiq still holds stays counted (peer re-check).
        XCTAssertEqual(resident, [a.id], "the running model was dropped from the ledger")
        let optiqHas = await c.optiq.residentModelID
        XCTAssertEqual(optiqHas, a.id)
    }

    /// R3 (Fares, 2026-11-16): code that appears in a folder after the
    /// registry's last scan is caught just before the load; code you allowed,
    /// unchanged, still loads.
    func testCodeAddedSinceTheLastScanIsCaughtBeforeTheLoad() async throws {
        let a = try world.optiq.model(params: ["chunk_delay": 0.05, "pieces": 30])   // about 1.5 s
        let b = try world.optiq.model()
        let (door, c) = try await open([a, b])
        let first = Task { try await door.chat(a.id, stream: true) }
        let busy = await ServingTestSupport.waitFor(10) { await c.core.snapshot.resident.contains { $0.id == a.id } }
        XCTAssertTrue(busy)
        let queued = Task { try await door.chat(b.id, stream: false) }
        try await Task.sleep(for: .milliseconds(300))
        // Written while b waits; the registry hasn't seen it.
        try "import os\n".write(to: b.facts.path.appendingPathComponent("modeling.py"), atomically: true, encoding: .utf8)
        _ = try await first.value
        let refused = try await queued.value
        XCTAssertEqual(refused.status, 400, refused.text)
        XCTAssertTrue(refused.text.contains("code"), refused.text)
        let resident = await c.core.snapshot.resident.map(\.id)
        XCTAssertEqual(resident, [a.id], "the model with new code was loaded, or the running one dropped")

        // The same code, allowed (its fingerprint is what the registry saw).
        let allowed = ServableModel(id: b.id, facts: b.facts, sizeBytes: b.sizeBytes, vision: b.vision, canLoad: true,
                                    loadBlockers: [], engine: b.engine, created: b.created, category: b.category,
                                    omlxID: b.omlxID, codeFingerprint: ModelCodeCheck.currentFingerprint(b.facts.path))
        XCTAssertNotNil(allowed.codeFingerprint)
        c.models.value = [a, allowed]
        let loaded = try await door.chat(b.id, stream: false)
        XCTAssertEqual(loaded.status, 200, loaded.text)
    }

    /// Running check, 2026-11-16: when making room means unloading two idle
    /// models on the same other engine, both go and the load goes ahead
    /// (the second used to be reported busy, its lease not yet released).
    func testTwoIdleModelsOnOneEngineAreUnloadedToMakeRoom() async throws {
        let chat = try world.model(), embed = try world.model(embedding: true)
        let o = try world.optiq.model(weightGB: 2)
        let c = world.core(models: [chat, embed, o], asker: ScriptedAsker(otherwise: .reply(LoadReply(.unloadAndLoad))))
        cores.append(c.core)
        let door = try await RunningDoor.start(c.core, logsDir: world.logs)
        doors.append(door)
        let first = try await door.chat(chat.id, stream: false)
        XCTAssertEqual(first.status, 200, first.text)
        _ = try await door.embeddings(["model": embed.id, "input": "x"])
        var resident = await c.core.snapshot.resident.map(\.id).sorted()
        XCTAssertEqual(resident, [chat.id, embed.id].sorted())

        // Room for the optiq model alone, and nothing else.
        guard case .fits(_, let need) = await c.core.contextCap(for: o, budget: 40_000_000_000) else { return XCTFail() }
        c.budget.value = need + MemoryMath.defaultEngineOverhead + 100_000_000
        let answer = try await door.chat(o.id, stream: false)
        XCTAssertEqual(answer.status, 200, answer.text)
        XCTAssertEqual(c.asker.questions.first?.unloadCandidates.sorted(), [chat.id, embed.id].sorted())
        resident = await c.core.snapshot.resident.map(\.id)
        XCTAssertEqual(resident, [o.id])
    }

    // MARK: Group B — memory and routing

    /// 2. A model loaded on optiq whose engine becomes oMLX (oMLX was
    /// installed) is unloaded from optiq before oMLX loads it: one copy, one
    /// entry in the ledger.
    func testAModelThatChangesEngineIsUnloadedFromTheOldOne() async throws {
        let x = try world.model()
        let onOptiq = ServableModel(id: x.id, facts: x.facts, sizeBytes: x.sizeBytes, vision: false, canLoad: true,
                                    loadBlockers: [], engine: .optiq, created: x.created, category: .chat, omlxID: x.omlxID)
        let (door, c) = try await open([onOptiq])
        let first = try await door.chat(x.id, stream: false)
        XCTAssertEqual(first.status, 200, first.text)
        var optiqHas = await c.optiq.residentModelID
        XCTAssertEqual(optiqHas, x.id)

        c.models.value = [x]   // its engine is now oMLX
        let second = try await door.chat(x.id, stream: false)
        XCTAssertEqual(second.status, 200, second.text)
        optiqHas = await c.optiq.residentModelID
        XCTAssertNil(optiqHas, "the optiq copy was left running")
        let resident = await c.core.snapshot.resident
        XCTAssertEqual(resident.map(\.id), [x.id])
        XCTAssertEqual(resident.first?.engine, .omlx)
    }

    /// 8. A model's memory is read fresh: weights that grow in place raise
    /// its reservation.
    func testAModelThatChangesInPlaceIsReservedAfresh() async throws {
        let m = try world.optiq.model(weightGB: 1)
        let c = world.core(models: [m])
        cores.append(c.core)
        let budget: Int64 = 40_000_000_000
        guard case .fits(_, let before) = await c.core.contextCap(for: m, budget: budget) else { return XCTFail("didn't fit") }
        let handle = try FileHandle(forWritingTo: m.facts.path.appendingPathComponent("model.safetensors"))
        try handle.truncate(atOffset: 3_000_000_000)
        try handle.close()
        guard case .fits(_, let after) = await c.core.contextCap(for: m, budget: budget) else { return XCTFail("didn't fit") }
        XCTAssertGreaterThan(after, before + 1_900_000_000, "the old figure was kept")
    }

    // MARK: Group C — engines, shutdown, housekeeping

    /// 5 (plan §3's done-when). A repair drains the running engine: the
    /// answer running now finishes, the engine stops, and a request that
    /// arrives during the swap waits for it, then starts the engine again.
    func testASwapDrainsTheEngineAndHoldsRequestsUntilItsDone() async throws {
        let a = try world.optiq.model(params: ["chunk_delay": 0.05, "pieces": 30])   // about 1.5 s
        let (door, c) = try await open([a])
        let answer = Task { try await door.chat(a.id, stream: true) }
        let busy = await ServingTestSupport.waitFor(10) { await c.core.snapshot.resident.contains { $0.id == a.id } }
        XCTAssertTrue(busy)

        let control = ServingRuntimeControl(core: c.core, downloadsRunning: { false })
        let wasRunning = try await control.drainAndStop(.optiq)
        XCTAssertTrue(wasRunning)
        let finished = try await answer.value
        XCTAssertEqual(finished.status, 200)
        XCTAssertTrue(finished.hasDone, "the running answer was cut off")
        let running = await c.optiq.isRunning
        XCTAssertFalse(running, "optiq wasn't stopped for the swap")
        let resident = await c.core.snapshot.resident
        XCTAssertTrue(resident.isEmpty, "\(resident)")

        let during = Task { try await door.chat(a.id, stream: false) }
        try await Task.sleep(for: .milliseconds(500))
        let startedEarly = await c.optiq.isRunning
        XCTAssertFalse(startedEarly, "a request started optiq during the swap")
        await control.resume(.optiq, wasRunning: true)
        let after = try await during.value
        XCTAssertEqual(after.status, 200, after.text)
    }
}
