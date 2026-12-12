// SPDX-License-Identifier: Apache-2.0
//
// The memory gate's decisions and the admission rules (plan §5, M3), through
// ServingCore and a fake optiq: what the core asks, what it loads, and what
// it refuses. Starts processes, so it runs as its own class in
// Scripts/test.sh.
//
// Numbers: a 1 GB fake model reserves FakeOptiqWorld.reservation(weightGB: 1)
// (about 1.12 GB at its 8,192-token cap), plus optiq's 0.5 GB default
// overhead.
//
// In M3 optiq is the only engine mlx-bar runs, and a swap is weighed as if
// the old model were gone, so check 1 (over budget) can only fail when other
// engines hold memory. Those cases seed the ledger with oMLX and Apple
// entries, as M4 and M5 will.

import Foundation
import XCTest
@testable import MLXBarCore

final class GateServingTests: XCTestCase {
    var world: FakeOptiqWorld!
    var cores: [ServingCore] = []

    static let oneGB = FakeOptiqWorld.reservation(weightGB: 1) + MemoryMath.defaultEngineOverhead

    override func setUpWithError() throws {
        world = try FakeOptiqWorld()
    }

    override func tearDown() async throws {
        for c in cores { await c.stopEverything() }
        let gone = await ServingTestSupport.waitFor(15) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake engine outlived its test")
    }

    private func make(_ models: [ServableModel], _ asker: ScriptedAsker = ScriptedAsker(),
                      budgetGB: Double = 40, spareGB: Double = 40, askBeforeLoading: Bool = true,
                      questionTimeout: Duration = .seconds(60)) -> FakeOptiqWorld.Core {
        let c = world.core(models: models, asker: asker, budgetGB: budgetGB, spareGB: spareGB,
                           askBeforeLoading: askBeforeLoading, questionTimeout: questionTimeout)
        cores.append(c.core)
        return c
    }

    /// Loads (through the gate) and releases at once. The error, if refused.
    private func load(_ c: FakeOptiqWorld.Core, _ m: ServableModel) async -> ServingError? {
        do {
            let s = try await c.core.acquire(modelID: m.id)
            await c.core.release(s)
            return nil
        } catch let e as ServingError {
            return e
        } catch {
            XCTFail("unexpected \(error)")
            return nil
        }
    }

    private func resident(_ c: FakeOptiqWorld.Core) async -> [String] {
        await c.core.snapshot.resident.map(\.id).sorted()
    }

    private func seedAppleAndOMLX(_ c: FakeOptiqWorld.Core) async {
        await c.core.seedResidentForTesting(LedgerEntry(modelID: "apple/fm", engine: .apple, reservation: 2_200_000_000,
                                                        lastUsed: Date(timeIntervalSince1970: 100)))
        await c.core.seedResidentForTesting(LedgerEntry(modelID: "omlx/embed", engine: .omlx, reservation: 3_000_000_000,
                                                        lastUsed: Date(timeIntervalSince1970: 200)))
    }

    // MARK: Gate decisions

    func testAModelThatFitsLoadsWithoutAsking() async throws {
        let m = try world.model()
        let c = make([m])
        let error = await load(c, m)
        XCTAssertNil(error)
        XCTAssertTrue(c.asker.questions.isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id])
        XCTAssertEqual(world.events("start", m).count, 1)
        let running = await c.engine.residentModelID
        XCTAssertEqual(running, m.id)
    }

    /// Other apps using memory: the question names the numbers, Cancel
    /// declines with a 503 and starts nothing.
    func testOtherAppsAsksAndCancelStartsNothing() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.cancel))]), spareGB: 1)
        let error = await load(c, m)
        XCTAssertEqual(error?.httpStatus, 503)
        XCTAssertTrue(error?.description.contains("Other apps are using memory") ?? false, "\(String(describing: error))")
        let q = try XCTUnwrap(c.asker.questions.first)
        XCTAssertEqual(q.verdict, .otherApps(needed: Self.oneGB, spare: 1_000_000_000))
        XCTAssertNil(q.unloadCandidate)
        XCTAssertTrue(q.fromClient)
        XCTAssertTrue(world.events("start").isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [])
    }

    func testOtherAppsLoadAnywayLoads() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.loadAnyway))]), spareGB: 1)
        let error = await load(c, m)
        XCTAssertNil(error)
        XCTAssertEqual(c.asker.questions.count, 1)
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id])
    }

    func testPressureWarningAsksAndLoadAnywayLoads() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.loadAnyway))]))
        c.pressure.value = .warning
        let error = await load(c, m)
        XCTAssertNil(error)
        XCTAssertEqual(c.asker.questions.map(\.verdict), [.pressureWarning])
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id])
    }

    /// Nothing overrides critical pressure, and there's no question to ask.
    func testCriticalPressureRefusesWithoutAsking() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker(otherwise: .reply(LoadReply(.loadAnyway))))
        c.pressure.value = .critical
        let error = await load(c, m)
        XCTAssertEqual(error?.httpStatus, 503)
        XCTAssertTrue(error?.description.contains("critical") ?? false)
        XCTAssertTrue(c.asker.questions.isEmpty)
        XCTAssertTrue(world.events("start").isEmpty)
    }

    /// Over budget: the only offer is "Unload X and load", X the fewest idle
    /// models (least recently used first) that make room; here one is enough.
    func testOverBudgetOffersUnloadAndLoad() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.unloadAndLoad))]), budgetGB: 6)
        await seedAppleAndOMLX(c)   // 2.2 + 3.5 + 1.62 = 7.3 GB > 6
        let error = await load(c, m)
        XCTAssertNil(error)
        let q = try XCTUnwrap(c.asker.questions.first)
        guard case .overBudget(let shortfall, let unloadable) = q.verdict else { return XCTFail("\(q.verdict)") }
        XCTAssertEqual(shortfall, 2_200_000_000 + 3_500_000_000 + Self.oneGB - 6_000_000_000)
        XCTAssertEqual(unloadable, ["apple/fm"], "Apple's model alone makes room")
        XCTAssertEqual(q.unloadCandidates, ["apple/fm"])
        XCTAssertTrue(q.reason.contains("over mlx-bar's memory budget"))
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id, "omlx/embed"].sorted())
    }

    /// The budget is the GPU's limit, so "Load anyway" can't get past it.
    func testOverBudgetHasNoLoadAnyway() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.loadAnyway))]), budgetGB: 6)
        await seedAppleAndOMLX(c)
        let error = await load(c, m)
        XCTAssertEqual(error?.httpStatus, 503)
        XCTAssertTrue(world.events("start").isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, ["apple/fm", "omlx/embed"])
    }

    /// A swap on optiq doesn't ask: the new model is weighed as if the old
    /// one were gone. There's room for B alone, not for A and B together.
    func testOptiqSwapGoesAheadWithoutAskingWhenTheNewModelFits() async throws {
        let a = try world.model(), b = try world.model()
        let c = make([a, b], ScriptedAsker(otherwise: .reply(LoadReply(.cancel))))
        let first = await load(c, a)
        XCTAssertNil(first)
        // "start NAME PID PORT"
        let aPID = try XCTUnwrap(Int32(world.events("start", a).first?.split(separator: " ")[2] ?? ""))
        c.spare.value = Self.oneGB + 50_000_000   // < A + B
        let second = await load(c, b)
        XCTAssertNil(second)
        XCTAssertTrue(c.asker.questions.isEmpty, "a swap that fits asked anyway")
        let ids = await resident(c)
        XCTAssertEqual(ids, [b.id])
        let notice = await c.core.snapshot.lastNotice
        XCTAssertTrue(notice?.contains("Swapped \(a.id) out") ?? false, "\(String(describing: notice))")
        XCTAssertNotEqual(kill(aPID, 0), 0, "A's process is still running")
        XCTAssertEqual(world.events("start").count, 2)
    }

    /// A swap still asks when the new model doesn't fit even alone.
    func testOptiqSwapAsksWhenTheNewModelDoesntFitEvenAlone() async throws {
        let a = try world.model(), b = try world.model()
        let c = make([a, b], ScriptedAsker([.reply(LoadReply(.cancel))]))
        _ = await load(c, a)
        c.spare.value = 500_000_000
        let error = await load(c, b)
        XCTAssertEqual(error?.httpStatus, 503)
        XCTAssertEqual(c.asker.questions.count, 1)
        let ids = await resident(c)
        XCTAssertEqual(ids, [a.id], "a declined swap must leave the old model running")
        let running = await c.engine.residentModelID
        XCTAssertEqual(running, a.id)
    }

    /// At critical pressure, mlx-bar asks to unload the idle model.
    func testCriticalPressureOffersToUnloadTheIdleModel() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.unloadAndLoad))]))
        _ = await load(c, m)
        await c.core.pressureChanged(to: .critical)
        let q = try XCTUnwrap(c.asker.questions.first)
        XCTAssertEqual(q.verdict, .pressureCritical)
        XCTAssertEqual(q.unloadCandidate, m.id)
        XCTAssertFalse(q.fromClient)
        let ids = await resident(c)
        XCTAssertEqual(ids, [])
        let running = await c.engine.isRunning
        XCTAssertFalse(running)
    }

    // MARK: Admission

    /// When one idle model isn't enough, the offer names every model that
    /// together makes room, and answering it unloads them all and loads,
    /// asked once (running check, 2026-11-16: offering one model that
    /// couldn't make room unloaded it for nothing).
    func testAnOfferNamesEveryModelNeededToMakeRoom() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker(otherwise: .reply(LoadReply(.unloadAndLoad))), budgetGB: 5)
        await seedAppleAndOMLX(c)   // without Apple's model: 3.5 + 1.62 = 5.12 GB, still > 5
        let error = await load(c, m)
        XCTAssertNil(error, "\(String(describing: error))")
        XCTAssertEqual(c.asker.questions.count, 1, "asked again after the unload")
        XCTAssertEqual(c.asker.questions.first?.unloadCandidates, ["apple/fm", "omlx/embed"])
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id])
    }

    /// "Don't ask again", over budget: the least recently used idle model is
    /// unloaded, with a notice.
    func testDontAskAgainOverBudgetUnloadsTheLeastRecentlyUsedModel() async throws {
        let m = try world.model()
        // Room once Apple's model alone is gone: oMLX's 3 GB model and its
        // overhead, the new model with its own, and a little to spare.
        let budget = Double(3_500_000_000 + Self.oneGB + 50_000_000) / 1e9
        let c = make([m], ScriptedAsker(otherwise: .reply(LoadReply(.cancel))), budgetGB: budget, askBeforeLoading: false)
        await seedAppleAndOMLX(c)
        let error = await load(c, m)
        XCTAssertNil(error)
        XCTAssertTrue(c.asker.questions.isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id, "omlx/embed"].sorted())
        let notice = await c.core.snapshot.lastNotice
        XCTAssertTrue(notice?.contains("Unloaded apple/fm to make room") ?? false, "\(String(describing: notice))")
    }

    /// "Don't ask again" unloads every idle model needed to make room.
    func testDontAskAgainOverBudgetUnloadsWhatMakesRoom() async throws {
        let m = try world.model()
        let c = make([m], budgetGB: 5, askBeforeLoading: false)
        await seedAppleAndOMLX(c)
        let error = await load(c, m)
        XCTAssertNil(error, "\(String(describing: error))")
        let ids = await resident(c)
        XCTAssertEqual(ids, [m.id])
    }

    /// Answering with "Don't ask again" stops the next question: other apps
    /// then load anyway, with a notice.
    func testDontAskAgainStopsFurtherQuestions() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.reply(LoadReply(.loadAnyway, dontAskAgain: true))]), spareGB: 1)
        let first = await load(c, m)
        XCTAssertNil(first)
        await c.core.unload(m.id)
        let second = await load(c, m)
        XCTAssertNil(second)
        XCTAssertEqual(c.asker.questions.count, 1)
        let notice = await c.core.snapshot.lastNotice
        XCTAssertTrue(notice?.contains("Don't ask again") ?? false, "\(String(describing: notice))")
        XCTAssertEqual(world.events("start").count, 2)
    }

    /// An unanswered question expires: the request fails, the question is
    /// withdrawn, and a click after that starts nothing.
    func testAnExpiredHoldDeclinesAndALateClickStartsNothing() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.wait]), spareGB: 1, questionTimeout: .seconds(1))
        let start = ContinuousClock.now
        let error = await load(c, m)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(error?.httpStatus, 503)
        XCTAssertTrue(error?.description.contains("No answer within 1 seconds") ?? false, "\(String(describing: error))")
        let q = try XCTUnwrap(c.asker.questions.first)
        XCTAssertTrue(c.asker.withdrawn.contains(q.id))
        XCTAssertEqual(c.asker.waiting, 0)

        // The late click.
        XCTAssertFalse(c.asker.answer(q.id, LoadReply(.loadAnyway)), "the question was still up")
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(world.events("start").isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [])
    }

    /// An asker that ignores the timeout and answers late anyway: the late
    /// answer is discarded and nothing starts.
    func testALateReplyFromAStubbornAskerStartsNothing() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.stubborn(.milliseconds(1500), LoadReply(.loadAnyway))]), spareGB: 1,
                     questionTimeout: .seconds(1))
        let error = await load(c, m)
        XCTAssertEqual(error?.httpStatus, 503)
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(world.events("start").isEmpty)
        let ids = await resident(c)
        XCTAssertEqual(ids, [])
    }

    /// A client that leaves while the question is up gives up the question
    /// and its place: the next request goes straight through.
    func testAClientThatLeavesWhileAskedGivesUpTheQuestion() async throws {
        let m = try world.model()
        let c = make([m], ScriptedAsker([.wait, .reply(LoadReply(.loadAnyway))]), spareGB: 1)
        let core = c.core
        let leaving = Task { try await core.acquire(modelID: m.id) }
        let asked = await ServingTestSupport.waitFor(5) { c.asker.waiting == 1 }
        XCTAssertTrue(asked)
        leaving.cancel()
        let result = await leaving.result
        if case .success = result { XCTFail("a cancelled request was served") }
        let down = await ServingTestSupport.waitFor(5) { c.asker.waiting == 0 }
        XCTAssertTrue(down, "the question stayed up after the client left")

        let start = ContinuousClock.now
        let error = await load(c, m)
        XCTAssertNil(error)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        XCTAssertEqual(world.events("start").count, 1)
    }

    /// Unknown, blocked and too-big models are refused before the gate.
    func testUnknownBlockedAndTooBigModels() async throws {
        let ok = try world.model()
        let big = try world.model(weightGB: 30)
        let f = ok.facts
        let blocked = ServableModel(id: "fake/blocked", facts: f, sizeBytes: 1, vision: false, canLoad: false,
                                    loadBlockers: ["It contains code."], engine: .optiq, created: nil)
        let c = make([ok, big, blocked], budgetGB: 12)
        let unknown = await load(c, try world.model())
        XCTAssertEqual(unknown?.httpStatus, 404)
        let tooBig = await load(c, big)
        XCTAssertEqual(tooBig?.httpStatus, 400)
        XCTAssertTrue(tooBig?.description.contains("too big for this Mac") ?? false)
        let refused = await load(c, blocked)
        XCTAssertEqual(refused?.httpStatus, 400)
        XCTAssertTrue(refused?.description.contains("contains code") ?? false)
        let catalog = await c.core.catalog().map(\.id)
        XCTAssertEqual(catalog, [ok.id], "too-big and blocked models aren't listed")
        XCTAssertTrue(world.events("start").isEmpty)
    }
}
