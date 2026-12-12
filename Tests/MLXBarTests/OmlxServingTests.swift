// SPDX-License-Identifier: Apache-2.0
//
// Loading and unloading on oMLX through the serving core (plan §7, M5, "Done
// when", against a fake oMLX admin API): pins, failed and cancelled loads,
// context caps, the folder checks, the ceiling following optiq, a sources
// change, oMLX stopping with its last model, R21 with both engines, two
// engines racing the gate, and the embedding peak. Starts processes, so it
// runs as its own class in Scripts/test.sh.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class OmlxServingTests: XCTestCase {
    var world: FakeOmlxWorld!
    var cores: [ServingCore] = []

    override func setUpWithError() throws {
        world = try FakeOmlxWorld()
    }

    override func tearDown() async throws {
        for c in cores { await c.stopEverything() }
        let gone = await ServingTestSupport.waitFor(15) { self.world.allEnginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake engine outlived its test")
    }

    private func make(_ models: [ServableModel], asker: ScriptedAsker = ScriptedAsker(), budgetGB: Double = 40,
                      spareGB: Double = 40) -> FakeOmlxWorld.Core {
        let c = world.core(models: models, asker: asker, budgetGB: budgetGB, spareGB: spareGB)
        cores.append(c.core)
        return c
    }

    @discardableResult
    private func load(_ c: FakeOmlxWorld.Core, _ m: ServableModel) async -> Error? {
        do {
            let s = try await c.core.acquire(modelID: m.id)
            await c.core.release(s)
            return nil
        } catch {
            return error
        }
    }

    private func resident(_ c: FakeOmlxWorld.Core) async -> [String] {
        await c.core.snapshot.resident.map(\.id).sorted()
    }

    private func oid(_ m: ServableModel) -> String { m.omlxID! }

    private static func attempt(_ core: ServingCore, _ id: String) async -> Result<EngineSession, Error> {
        do { return .success(try await core.acquire(modelID: id)) } catch { return .failure(error) }
    }

    // MARK: Pins

    /// Pins left on disk are cleared while oMLX is stopped, and its ceiling
    /// is in its settings before it starts; then every load pins the model
    /// and confirms it, and only then loads.
    func testPinsAreClearedWhileStoppedThenSetBeforeEveryLoad() async throws {
        let a = try world.model(), b = try world.model(embedding: true)
        try JSONSerialization.data(withJSONObject: ["models": [oid(a): ["is_pinned": true], oid(b): ["is_pinned": true]]])
            .write(to: world.home.appendingPathComponent("model_settings.json"))
        let c = make([a, b])
        let first = await load(c, a)
        XCTAssertNil(first)
        let second = await load(c, b)
        XCTAssertNil(second)

        XCTAssertEqual(world.starts.count, 1)
        XCTAssertEqual(world.starts.first?["pinned_at_start"] as? [String], [], "a stale pin survived the start")
        XCTAssertTrue(world.events("preload").isEmpty)
        for m in [a, b] {
            let pin = try XCTUnwrap(world.index("pin \(oid(m)) 1"), "\(m.id) wasn't pinned: \(world.events)")
            let loadStart = try XCTUnwrap(world.index("load-start \(oid(m))"))
            XCTAssertLessThan(pin, loadStart, "\(m.id) loaded before its pin")
        }
        XCTAssertEqual(world.ceilings.count, 1, "one start, one ceiling")
        XCTAssertEqual(world.ceilings.first ?? 0, OmlxEngine.ceilingGiB(40_000_000_000), accuracy: 1e-9, "the budget, in GiB")
        XCTAssertTrue(world.events("global-settings-post").isEmpty, "mlx-bar called the admin API that saves the key")
        let status = try await c.omlx.status()
        XCTAssertTrue(status.allSatisfy { $0.pinned && $0.loaded }, "\(status)")
        let ids = await resident(c)
        XCTAssertEqual(ids, [a.id, b.id].sorted())
        XCTAssertTrue(world.events("autoload").isEmpty, "oMLX loaded something by itself")
    }

    /// A pin that fails, or answers but doesn't take, stops the load: nothing
    /// is loaded, the reservation goes, and oMLX (holding nothing) stops.
    func testAFailedPinStopsTheLoad() async throws {
        for behaviour in ["fail_pin", "ignore_pin"] {
            let m = try world.model()
            try world.behave([behaviour: true])
            let c = make([m])
            let error = await load(c, m)
            let serving = try XCTUnwrap(error as? ServingError, "\(behaviour): \(String(describing: error))")
            XCTAssertEqual(serving.httpStatus, 502, behaviour)
            XCTAssertTrue(world.events("load-start", oid(m)).isEmpty, "\(behaviour): loaded without a pin")
            let ids = await resident(c)
            XCTAssertEqual(ids, [], behaviour)
            let counted = await c.core.snapshot.counted
            XCTAssertEqual(counted, 0, "\(behaviour): the reservation was kept")
            let running = await c.omlx.isRunning
            XCTAssertFalse(running, "\(behaviour): oMLX kept running with nothing in it")
        }
    }

    // MARK: Failed and cancelled loads

    /// A failed load clears its pin and releases its reservation; a model
    /// already resident stays, and so does oMLX.
    func testAFailedLoadClearsItsPinAndReleasesItsReservation() async throws {
        let keep = try world.model(), m = try world.model()
        let c = make([keep, m])
        let first = await load(c, keep)
        XCTAssertNil(first)
        let before = await c.core.snapshot.counted
        try world.behave(["fail_load": true])
        let error = await load(c, m)
        XCTAssertEqual((error as? ServingError)?.httpStatus, 502, "\(String(describing: error))")

        let pinned = try XCTUnwrap(world.index("pin \(oid(m)) 1"))
        let failed = try XCTUnwrap(world.index("load-failed \(oid(m))"))
        let unpinned = try XCTUnwrap(world.index("pin \(oid(m)) 0"), "the pin wasn't cleared: \(world.events)")
        XCTAssertLessThan(pinned, failed)
        XCTAssertLessThan(failed, unpinned)
        let ids = await resident(c)
        XCTAssertEqual(ids, [keep.id])
        let after = await c.core.snapshot.counted
        XCTAssertEqual(after, before, "the failed load's reservation was kept")
        let status = try await c.omlx.status().first { $0.id == oid(m) }
        XCTAssertEqual(status?.pinned, false)
        XCTAssertEqual(status?.loaded, false)
        let running = await c.omlx.isRunning
        XCTAssertTrue(running, "oMLX still holds a model")

        // Alone, a failed load also stops oMLX.
        await c.core.unload(keep.id)
        let error2 = await load(c, m)
        XCTAssertNotNil(error2)
        let stopped = await c.omlx.isRunning
        XCTAssertFalse(stopped)
        let counted = await c.core.snapshot.counted
        XCTAssertEqual(counted, 0)
    }

    /// A load whose client leaves clears its pin and releases its
    /// reservation, with another model still in oMLX.
    func testACancelledLoadClearsItsPinAndReleasesItsReservation() async throws {
        let keep = try world.model(), m = try world.model()
        let c = make([keep, m])
        let first = await load(c, keep)
        XCTAssertNil(first)
        let before = await c.core.snapshot.counted
        try world.behave(["load_delay": 3])
        let core = c.core
        let leaving = Task { try await core.acquire(modelID: m.id) }
        let started = await ServingTestSupport.waitFor(10) { !self.world.events("load-start", self.oid(m)).isEmpty }
        XCTAssertTrue(started)
        leaving.cancel()
        let result = await leaving.result
        if case .success(let s) = result {
            await c.core.release(s)
            XCTFail("a cancelled load was served")
        }

        // Fixed 2026-11-16: the cleanup runs in a task of its own, so the
        // unpin reaches oMLX, and the cancelled model is unloaded.
        let cleared = await ServingTestSupport.waitFor(10) { !self.world.events("pin", self.oid(m)).filter { $0.hasSuffix(" 0") }.isEmpty }
        XCTAssertTrue(cleared, "the cancelled load's pin wasn't cleared: \(world.events)")
        // The load oMLX went on with is undone: it waits out the load (409),
        // then unloads, so nothing stays in oMLX that mlx-bar doesn't count.
        let undone = await ServingTestSupport.waitFor(15) { self.world.index("unloaded \(self.oid(m))") != nil }
        XCTAssertTrue(undone, "the cancelled model stayed loaded in oMLX: \(world.events)")
        let status = try await c.omlx.status().first { $0.id == oid(m) }
        XCTAssertEqual(status?.pinned, false)
        XCTAssertEqual(status?.loaded, false)
        let running = await c.omlx.isRunning
        XCTAssertTrue(running, "a cleanup that worked must not stop oMLX")
        let ids = await resident(c)
        XCTAssertEqual(ids, [keep.id])
        let after = await c.core.snapshot.counted
        XCTAssertEqual(after, before, "the cancelled load's reservation was kept")
        try world.behave([:])
        // The core is free for the next request.
        let next = await load(c, keep)
        XCTAssertNil(next)
    }

    // MARK: Context caps

    /// Each chat model's cap is set before it loads and read back; it's the
    /// cap clients see. Embedding models get none. A cap that doesn't take
    /// stops the load.
    func testEachChatModelsContextCapIsSetAndReadBack() async throws {
        let small = try world.model(weightGB: 1), big = try world.model(weightGB: 4)
        let e = try world.model(embedding: true)
        let refused = try world.model()
        let c = make([small, big, e, refused], budgetGB: 12)
        for m in [small, big, e] {
            let error = await load(c, m)
            XCTAssertNil(error, "\(m.id): \(String(describing: error))")
        }
        let snapshot = await c.core.snapshot.resident
        let catalog = await c.core.catalog()
        let status = try await c.omlx.status()
        for m in [small, big] {
            let set = world.events("ctx", oid(m))
            XCTAssertEqual(set.count, 1, "\(m.id): \(world.events)")
            let cap = try XCTUnwrap(Int(set.first?.split(separator: " ").last ?? ""))
            XCTAssertEqual(snapshot.first { $0.id == m.id }?.contextCap, cap)
            XCTAssertEqual(catalog.first { $0.id == m.id }?.contextCap, cap)
            XCTAssertEqual(status.first { $0.id == oid(m) }?.maxContextWindow, cap)
            XCTAssertLessThan(try XCTUnwrap(world.index("ctx \(oid(m))")), try XCTUnwrap(world.index("load-start \(oid(m))")))
        }
        // The cap is fixed per model by the budget, worked out with the model
        // alone.
        let bigCap = try XCTUnwrap(snapshot.first { $0.id == big.id }?.contextCap)
        guard case .fits(let expected, _) = MemoryMath.contextCap(
            ModelMemorySpec(weightBytes: 4 * FakeOptiqWorld.gb, cacheBytesPerToken: FakeOptiqWorld.cachePerToken,
                            fixedCacheBytes: 0, nativeContext: FakeOptiqWorld.nativeContext),
            budget: 12 * FakeOptiqWorld.gb) else { return XCTFail("the big model should fit") }
        XCTAssertEqual(bigCap, expected)
        XCTAssertTrue(world.events("ctx", oid(e)).isEmpty, "an embedding model got a context cap")

        try world.behave(["ignore_ctx": true])
        let error = await load(c, refused)
        XCTAssertNotNil(error)
        XCTAssertTrue(world.events("load-start", oid(refused)).isEmpty, "loaded with a cap that didn't take")
        let ids = await resident(c)
        XCTAssertFalse(ids.contains(refused.id))
    }

    // MARK: Folders and source paths

    /// After each start, the folders oMLX says it reads must be ones mlx-bar
    /// gave it, and every model it lists must come from them. A wrong
    /// source_path, none, or an extra folder stops oMLX and is reported.
    func testAFolderMismatchStopsOmlxAndIsReported() async throws {
        let elsewhere = world.root.appendingPathComponent("not given", isDirectory: true).path
        for (behaviour, value) in [("wrong_source_path", true as Any), ("no_path", true), ("extra_dir", elsewhere)] {
            let m = try world.model()
            try world.behave([behaviour: value])
            let c = make([m])
            let error = await load(c, m)
            let message = (error as? ServingError)?.description ?? String(describing: error)
            XCTAssertTrue(message.contains("reading folders mlx-bar didn't give it"), "\(behaviour): \(message)")
            let running = await c.omlx.isRunning
            XCTAssertFalse(running, "\(behaviour): oMLX kept running")
            let gone = await ServingTestSupport.waitFor(10) { self.world.enginePIDs.isEmpty }
            XCTAssertTrue(gone, behaviour)
            XCTAssertTrue(world.events("pin").isEmpty, "\(behaviour): pinned after a mismatch")
            let ids = await resident(c)
            XCTAssertEqual(ids, [], behaviour)
            let lastError = await c.core.snapshot.lastError
            XCTAssertNotNil(lastError, "\(behaviour): the mismatch wasn't reported")
        }
    }

    /// oMLX's name for a model is found by the model's own folder: a
    /// same-named folder earlier in oMLX's list (which oMLX serves under the
    /// name) means the vetted folder isn't listed, so the load is refused
    /// before the pin.
    func testANameThatPointsAtAnotherFolderIsRefused() async throws {
        _ = try world.model("twin", in: world.sourceA, publisher: "first")
        let vetted = try world.model("twin", in: world.sourceB, publisher: "second")
        world.folders.value = OmlxFolders(modelDirs: [world.ownModels, world.sourceA, world.sourceB], hfCache: nil)
        let c = make([vetted])
        let error = await load(c, vetted)
        let message = (error as? ServingError)?.description ?? String(describing: error)
        XCTAssertTrue(message.contains("oMLX doesn't list"), message)
        XCTAssertTrue(world.events("pin").isEmpty, "pinned the wrong folder's model")
        XCTAssertTrue(world.events("load-start").isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [])
    }

    /// The name used to unload is the one recorded at load, found by path:
    /// a model that left the registry after loading (a source disconnected)
    /// is still unloaded by that name, and one whose registry name differs
    /// from oMLX's loads by its folder anyway.
    func testUnloadsUseTheNameRecordedAtLoad() async throws {
        let a = try world.model(), b = try world.model(omlxID: .some("not-omlx-s-name"))
        let c = make([a, b])
        for m in [a, b] { let e = await load(c, m); XCTAssertNil(e, "\(m.id): \(String(describing: e))") }
        let folderName = b.facts.path.lastPathComponent
        XCTAssertNotNil(world.index("load-start \(folderName)"), "b wasn't loaded by its folder: \(world.events)")

        c.models.value = [b]   // a leaves the registry
        await c.core.unload(a.id)
        XCTAssertNotNil(world.index("pin \(oid(a)) 0"), "a wasn't unpinned: \(world.events)")
        XCTAssertNotNil(world.index("unloaded \(oid(a))"), "a wasn't unloaded by its recorded name")
        var running = await c.omlx.isRunning
        XCTAssertTrue(running)
        await c.core.unload(b.id)
        XCTAssertNotNil(world.index("unloaded \(folderName)"))
        running = await c.omlx.isRunning
        XCTAssertFalse(running, "oMLX should stop with its last model")
        let recorded = await c.core.omlxResident
        XCTAssertTrue(recorded.isEmpty, "\(recorded)")
    }

    // MARK: The ceiling

    /// oMLX's ceiling is mlx-bar's budget minus what optiq and Apple's model
    /// count for: written into its settings (in GiB) before each start, then
    /// changed live while it runs, with the key cleared from its settings
    /// file straight after each change. A settings file that can't be
    /// written stops the start.
    func testTheCeilingIsTheBudgetMinusTheOtherEngines() async throws {
        let a = try world.model(), b = try world.model(), d = try world.model(), refused = try world.model()
        let o = try world.optiq.model()
        let c = make([a, b, d, refused, o], budgetGB: 40)

        let r1 = await load(c, o)
        XCTAssertNil(r1)
        let optiqCounted = await c.core.ledger.counted(.optiq)
        XCTAssertGreaterThanOrEqual(optiqCounted, FakeOptiqWorld.reservation(weightGB: 1) + MemoryMath.defaultEngineOverhead)
        let r2 = await load(c, a)
        XCTAssertNil(r2)
        await c.core.unload(a.id)            // oMLX stops with its last model
        await c.core.unload(o.id)
        let r3 = await load(c, b)            // starts again, optiq empty
        XCTAssertNil(r3)

        var ceilings = world.ceilings
        XCTAssertEqual(ceilings.count, 2, world.events.joined(separator: "\n"))
        guard ceilings.count == 2 else { return }
        XCTAssertEqual(ceilings[0], OmlxEngine.ceilingGiB(40 * FakeOptiqWorld.gb - optiqCounted), accuracy: 1e-9)
        XCTAssertEqual(ceilings[1], OmlxEngine.ceilingGiB(40_000_000_000), accuracy: 1e-9, "optiq's commitment left with its model")
        XCTAssertTrue(world.events("global-settings-post").isEmpty, "nothing moved while oMLX ran")
        XCTAssertGreaterThan(ceilings[1] - ceilings[0], 0.5, "the test needs optiq to move the ceiling by a step")

        // While oMLX runs, a new optiq commitment reaches it live, and the
        // key oMLX saves with the change is cleared straight after.
        let r4 = await load(c, o)
        XCTAssertNil(r4)
        await c.core.ceilingSyncSettled()
        ceilings = world.ceilings
        XCTAssertGreaterThanOrEqual(ceilings.count, 3, world.events.joined(separator: "\n"))
        let optiqNow = await c.core.ledger.counted(.optiq)
        XCTAssertEqual(ceilings.last ?? 0, OmlxEngine.ceilingGiB(40 * FakeOptiqWorld.gb - optiqNow), accuracy: 1e-9)
        let held = await c.omlx.heldCeilingGiB
        XCTAssertEqual(held, ceilings.last)
        let file = world.home.appendingPathComponent("settings.json")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(world.key.value), "the key stayed on disk")
        XCTAssertEqual(world.events("global-settings-post").count, ceilings.count - 2, "one call per live change")

        // A load on oMLX that doesn't move the others' share calls nothing.
        let posts = world.events("global-settings-post").count
        let r5 = await load(c, d)
        XCTAssertNil(r5)
        await c.core.ceilingSyncSettled()
        XCTAssertEqual(world.events("global-settings-post").count, posts)

        // Settings that can't be written: the start is refused.
        await c.core.stopEverything()
        let settings = world.home.appendingPathComponent("settings.json")
        try? FileManager.default.removeItem(at: settings)
        try FileManager.default.createDirectory(at: settings.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        let error = await load(c, refused)
        XCTAssertNotNil(error)
        XCTAssertEqual(world.starts.count, 2, "oMLX started without its settings")
        XCTAssertTrue(world.events("pin", oid(refused)).isEmpty)
    }

    // MARK: Sources

    /// A sources change while oMLX is idle restarts it on the new folders at
    /// the next load; the models it held leave the ledger, with a notice.
    func testASourcesChangeWhileIdleRestartsOmlxOnTheNewFolders() async throws {
        let a = try world.model(in: world.sourceA), b = try world.model(in: world.sourceB)
        let c = make([a, b])
        let first = await load(c, a)
        XCTAssertNil(first)
        let firstPID = try XCTUnwrap(world.starts.first?["pid"] as? Int)

        world.folders.value = OmlxFolders(modelDirs: [world.ownModels, world.sourceA, world.sourceB], hfCache: nil)
        let second = await load(c, b)
        XCTAssertNil(second, "\(String(describing: second))")
        XCTAssertEqual(world.starts.count, 2)
        XCTAssertEqual(world.starts.last?["model_dirs"] as? [String], [world.ownModels.path, world.sourceA.path, world.sourceB.path])
        XCTAssertEqual(world.starts.last?["pinned_at_start"] as? [String], [], "the old pins survived the restart")
        XCTAssertNotEqual(kill(Int32(firstPID), 0), 0, "the old oMLX is still running")
        let ids = await resident(c)
        XCTAssertEqual(ids, [b.id])
        let notice = await c.core.snapshot.lastNotice
        XCTAssertTrue(notice?.contains("folders changed") ?? false, "\(String(describing: notice))")
        XCTAssertTrue(notice?.contains(a.id) ?? false, "\(String(describing: notice))")
    }

    // MARK: Stopping

    /// oMLX stops when its last model unloads; each unload unpins first.
    func testOmlxStopsWhenItsLastModelUnloads() async throws {
        let a = try world.model(), b = try world.model(embedding: true)
        let c = make([a, b])
        for m in [a, b] { let e = await load(c, m); XCTAssertNil(e) }
        await c.core.unload(a.id)
        var running = await c.omlx.isRunning
        XCTAssertTrue(running, "oMLX stopped with a model left in it")
        let unpin = try XCTUnwrap(world.index("pin \(oid(a)) 0"))
        let unload = try XCTUnwrap(world.index("unload \(oid(a))"))
        XCTAssertLessThan(unpin, unload)
        XCTAssertNotNil(world.index("unloaded \(oid(a))"))
        var ids = await resident(c)
        XCTAssertEqual(ids, [b.id])

        await c.core.unload(b.id)
        running = await c.omlx.isRunning
        XCTAssertFalse(running)
        let gone = await ServingTestSupport.waitFor(10) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone)
        ids = await resident(c)
        XCTAssertEqual(ids, [])
        let measured = await c.core.ledger.measured[.omlx]
        XCTAssertNil(measured)
    }

    /// R21: stopping everything with optiq and oMLX both running leaves no
    /// process and no run record.
    func testStopEverythingWithBothEnginesLeavesNothingBehind() async throws {
        let a = try world.model(), o = try world.optiq.model()
        let c = make([a, o])
        for m in [a, o] { let e = await load(c, m); XCTAssertNil(e) }
        XCTAssertFalse(world.enginePIDs.isEmpty)
        XCTAssertFalse(world.optiq.enginePIDs.isEmpty)
        XCTAssertEqual(SupervisorRecordStore.all(runDir: world.optiq.runDir).count, 2)
        let begin = ContinuousClock.now
        await c.core.stopEverything()
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(15))
        let gone = await ServingTestSupport.waitFor(5) { self.world.allEnginePIDs.isEmpty }
        XCTAssertTrue(gone, "an engine outlived stopEverything")
        XCTAssertTrue(SupervisorRecordStore.all(runDir: world.optiq.runDir).isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [])
    }

    // MARK: Two engines, one gate

    /// Two admissions on different engines, each with its own lease, race
    /// for free memory that fits one: only one passes, the other is asked
    /// and declined.
    func testTwoAdmissionsOnDifferentEnginesRacingForTheSameFreeMemory() async throws {
        let one = FakeOptiqWorld.reservation(weightGB: 1) + MemoryMath.defaultEngineOverhead
        for round in 0..<3 {
            let a = try world.model(), o = try world.optiq.model()
            let c = make([a, o], asker: ScriptedAsker(otherwise: .reply(LoadReply(.cancel))),
                         spareGB: Double(one + 300_000_000) / 1e9)
            let core = c.core
            async let onOmlx = Self.attempt(core, a.id)
            async let onOptiq = Self.attempt(core, o.id)
            let results = await [onOmlx, onOptiq]
            var passed = 0
            for r in results {
                switch r {
                case .success(let s):
                    passed += 1
                    await core.release(s)
                case .failure(let e):
                    let serving = try XCTUnwrap(e as? ServingError, "round \(round): \(e)")
                    XCTAssertEqual(serving.httpStatus, 503, "round \(round): \(serving)")
                    XCTAssertTrue(serving.description.contains("Other apps are using memory"), "round \(round): \(serving)")
                }
            }
            XCTAssertEqual(passed, 1, "round \(round): both admissions passed on the same free memory")
            XCTAssertEqual(c.asker.questions.count, 1, "round \(round)")
            let ids = await resident(c)
            XCTAssertEqual(ids.count, 1, "round \(round): \(ids)")
            await core.stopEverything()
        }
    }

    // MARK: The embedding peak

    /// A full batch of 500 on an embedding model alone in oMLX stores its
    /// peak working memory (lifetime peak footprint minus the footprint
    /// before the batch); a small batch never stores or lowers it, and a
    /// batch with another model in oMLX stores nothing. A larger peak grows
    /// the resident model's reservation, and the peak survives a relaunch.
    func testTheEmbeddingPeakIsStoredOnlyFromAFullBatchAlone() async throws {
        let e = try world.model(weightGB: 0.2, embedding: true)
        let chat = try world.model()
        // A small peak stored earlier, so the first reservation is small.
        try JSONEncoder().encode([e.id: Int64(10_000_000)]).write(to: world.peaksURL)
        let c = make([e, chat])
        let door = try await RunningDoor.start(c.core, logsDir: world.logs)
        defer { Task { await door.stop() } }
        func reservation() async -> Int64? { await c.core.ledger.entry(e.id)?.reservation }
        func peak() async -> Int64? { await c.core.embeddingPeaks[e.id] }
        func batch(_ n: Int) async throws {
            let r = try await door.embeddings(["model": e.id, "input": (0..<n).map { "chunk \($0)" }, "encoding_format": "base64"])
            XCTAssertEqual(r.status, 200)
            // The lease (and the measurement) is released just after the reply.
            _ = await ServingTestSupport.waitFor(5) { await c.core.ledger.entry(e.id)?.busy == false }
        }

        // A small batch: nothing stored, nothing lowered.
        try await batch(2)
        let first = await reservation()
        let initial = try XCTUnwrap(first)
        XCTAssertEqual(initial, ModelMemorySpec.saturatingBytes((0.2e9 + 1e7) * 1.1))
        var stored = await peak()
        XCTAssertEqual(stored, 10_000_000, "a small batch changed the peak")

        // The first full batch, the first time the fake allocates: stored,
        // and the resident reservation grows.
        try world.behave(["alloc_mb": 150])
        try await batch(500)
        let measured = await ServingTestSupport.waitFor(5) { (await peak() ?? 0) > 10_000_000 }
        XCTAssertTrue(measured, "no peak from a full batch")
        stored = await peak()
        let full = try XCTUnwrap(stored)
        XCTAssertGreaterThan(full, 120_000_000, "the 150 MiB batch wasn't caught")
        XCTAssertLessThan(full, 2_000_000_000)
        let onDisk = try JSONDecoder().decode([String: Int64].self, from: Data(contentsOf: world.peaksURL))
        XCTAssertEqual(onDisk[e.id], full)
        let later = await reservation()
        let grown = try XCTUnwrap(later)
        XCTAssertEqual(grown, ModelMemorySpec.saturatingBytes((0.2e9 + Double(full)) * 1.1), "the resident reservation didn't grow")
        XCTAssertGreaterThan(grown, initial)

        // Read back by a new core, as at the next launch.
        let relaunched = world.core(models: [e]).core
        let again = await relaunched.embeddingPeaks[e.id]
        XCTAssertEqual(again, full)

        // Not alone: a bigger full batch stores nothing.
        let loaded = await load(c, chat)
        XCTAssertNil(loaded)
        try world.behave(["alloc_mb": 400])
        try await batch(500)
        try await Task.sleep(for: .milliseconds(300))
        stored = await peak()
        XCTAssertEqual(stored, full, "a peak was taken with another model in oMLX")

        // Alone again, a still bigger batch that isn't full stores nothing.
        await c.core.unload(chat.id)
        try world.behave(["alloc_mb": 600])
        try await batch(10)
        try await Task.sleep(for: .milliseconds(300))
        stored = await peak()
        XCTAssertEqual(stored, full, "a batch under 500 changed the peak")
        await door.stop()
    }

    // MARK: Unloading another engine's model

    /// An optiq load over budget whose only idle victim is on oMLX, while
    /// oMLX's lease is held by a running embedding batch: the victim isn't
    /// unloaded (that would cut the batch off), the load is declined with
    /// the reason, and the batch finishes.
    func testAGateUnloadNeverCutsOffAnotherEnginesAnswer() async throws {
        try world.behave(["embed_delay": 3])
        let victim = try world.model(), e = try world.model(weightGB: 0.1, embedding: true)
        let o = try world.optiq.model()
        let c = world.core(models: [victim, e, o], budgetGB: 4, askBeforeLoading: false)
        cores.append(c.core)
        for m in [victim, e] { let r = await load(c, m); XCTAssertNil(r, "\(m.id): \(String(describing: r))") }
        let door = try await RunningDoor.start(c.core, logsDir: world.logs)

        let batch = Task { try await door.embeddings(["model": e.id, "input": (0..<20).map { "c\($0)" }]) }
        let running = await ServingTestSupport.waitFor(10) { !self.world.events("request", self.oid(e)).isEmpty }
        XCTAssertTrue(running)
        let error = await load(c, o)
        let serving = try XCTUnwrap(error as? ServingError, "\(String(describing: error))")
        XCTAssertEqual(serving.httpStatus, 503)
        XCTAssertTrue(serving.description.contains("is answering a request"), serving.description)
        XCTAssertTrue(serving.description.contains(victim.id), serving.description)

        let reply = try await batch.value
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual((reply.json?["data"] as? [Any])?.count, 20)
        XCTAssertTrue(world.events("abort").isEmpty, "oMLX aborted a request")
        XCTAssertTrue(world.events("unload").isEmpty, "the victim was unloaded during the batch")
        XCTAssertTrue(world.optiq.events("start").isEmpty, "optiq loaded anyway")
        let ids = await resident(c)
        XCTAssertEqual(ids, [victim.id, e.id].sorted())

        // Once oMLX is idle, the same load unloads the victim and goes ahead.
        let again = await load(c, o)
        XCTAssertNil(again, "\(String(describing: again))")
        XCTAssertNotNil(world.index("unloaded \(oid(victim))"))
        let after = await resident(c)
        XCTAssertEqual(after, [e.id, o.id].sorted())
        await door.stop()
    }

    // MARK: Waiting behind a cold load

    /// An admission waiting behind another engine's cold load gives up at
    /// its limit with a 503, rather than waiting for ever.
    func testWaitingBehindAnotherColdLoadIsBounded() async throws {
        let slow = try world.optiq.model(params: ["load_delay": 5])
        let a = try world.model()
        let c = make([slow, a])
        await c.core.setColdLoadWaitLimitForTesting(.seconds(1))
        let core = c.core
        let loading = Task { try await core.acquire(modelID: slow.id) }
        let started = await ServingTestSupport.waitFor(10) { !self.world.optiq.events("start").isEmpty }
        XCTAssertTrue(started)
        let begin = ContinuousClock.now
        let error = await load(c, a)
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(4))
        let serving = try XCTUnwrap(error as? ServingError, "\(String(describing: error))")
        guard case .busy = serving else { return XCTFail("\(serving)") }
        XCTAssertEqual(serving.httpStatus, 503)
        XCTAssertTrue(world.starts.isEmpty, "oMLX started while it should have waited")
        let s = try await loading.value
        await c.core.release(s)
        // With the cold load over, it goes through.
        let next = await load(c, a)
        XCTAssertNil(next)
    }
}
