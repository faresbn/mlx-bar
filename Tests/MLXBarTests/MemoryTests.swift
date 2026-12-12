// SPDX-License-Identifier: Apache-2.0
//
// The memory ledger and the gate (plan §5, M3). Pure arithmetic against the
// configs of the four baseline rows (fixtures fetched from the Hub on
// 2026-11-15, Tests/fixtures/memory), in bytes (plan §11, R23).

import MLXBarCore
import XCTest

final class MemoryLedgerTests: XCTestCase {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("fixtures/memory")

    /// A spec from a fixture: the config's cache, the Hub's weight sizes.
    static func spec(_ name: String) throws -> ModelMemorySpec {
        let dir = fixtures.appendingPathComponent(name)
        let config = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("config.json"))) as? [String: Any]
        )
        let kv = (try? Data(contentsOf: dir.appendingPathComponent("kv_config.json"))).flatMap(ModelMemorySpec.kvPlan(fromJSON:))
        let weights = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("weights.json"))) as? [String: Any]
        )
        var spec = ModelMemorySpec.cache(fromConfig: config, kvPlan: kv)
        spec.weightBytes = try XCTUnwrap(weights["total"] as? Int64 ?? (weights["total"] as? Int).map(Int64.init))
        return spec
    }

    /// This Mac: 16 GiB, an 11.84 GB GPU limit, the default 3 GB reserve.
    static let thisMac = MemoryBudget(gpuWorkingSetLimit: 11_840_000_000, physicalMemory: 17_179_869_184, reserve: 3_000_000_000)

    func testBudgetIsTheSmallerOfGPULimitAndRAMLessReserve() {
        XCTAssertEqual(Self.thisMac.bytes, 11_840_000_000)
        let tightReserve = MemoryBudget(gpuWorkingSetLimit: 11_840_000_000, physicalMemory: 17_179_869_184, reserve: 8_000_000_000)
        XCTAssertEqual(tightReserve.bytes, 17_179_869_184 - 8_000_000_000)
    }

    /// Qwen3.5-9B, plain 4-bit: no kv_config, so 16-bit cache. 8 of 32 layers
    /// are full attention, the other 24 linear attention with fixed state.
    func testQwen35_9BPlainCacheArithmetic() throws {
        let spec = try Self.spec("mlx-community--Qwen3.5-9B-4bit")
        // 8 layers × 2 (K, V) × 4 KV heads × 256 dims × 2 bytes.
        XCTAssertEqual(spec.cacheBytesPerToken, 8 * 2 * 4 * 256 * 2)
        // 24 × (32 × 128 × 128 × 4 recurrent + 3 × (2×16×128 + 32×128) × 4 conv).
        XCTAssertEqual(spec.fixedCacheBytes, 24 * (32 * 128 * 128 * 4 + 3 * (2 * 16 * 128 + 32 * 128) * 4))
        XCTAssertEqual(spec.weightBytes, 5_950_221_072)
        XCTAssertEqual(spec.nativeContext, 262_144)

        guard case .fits(let tokens, let reservation) = MemoryMath.contextCap(spec, budget: Self.thisMac.bytes) else {
            return XCTFail("the 9B should fit this Mac")
        }
        // Processing a prompt costs 16 heads × the engine's chunk × 4 bytes per
        // token of context while it runs (2026-11-16): 32 KB on optiq, four
        // times that on oMLX.
        XCTAssertEqual(spec.attentionHeads, 16)
        XCTAssertEqual(MemoryMath.prefillBytesPerToken(spec, engine: .optiq), 16 * 512 * 4)
        XCTAssertEqual(MemoryMath.prefillBytesPerToken(spec, engine: .omlx), 16 * 2_048 * 4)
        // At 32K on optiq: 1.1 × (5.95 + 0.1 + 32,768 × (32 KB cache + 32 KB prompt)).
        XCTAssertEqual(Double(MemoryMath.reservation(spec, context: 32_768)) / 1e9, 8.97, accuracy: 0.05)
        XCTAssertLessThanOrEqual(tokens, MemoryMath.contextCeiling)
        XCTAssertGreaterThan(tokens, 32_768)
        XCTAssertEqual(tokens % 256, 0)
        XCTAssertEqual(reservation, MemoryMath.reservation(spec, context: tokens))
        XCTAssertLessThanOrEqual(reservation + MemoryMath.defaultEngineOverhead, Self.thisMac.bytes)
    }

    /// The OptiQ builds carry a kv_config with 4- and 8-bit layers, which
    /// makes their cache much smaller per token.
    func testKVConfigBitsShrinkTheCache() throws {
        let optiq4B = try Self.spec("mlx-community--Qwen3.5-4B-OptiQ-4bit")
        XCTAssertGreaterThan(optiq4B.cacheBytesPerToken, 0)
        let plain = ModelMemorySpec.cache(fromConfig: try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixtures.appendingPathComponent("mlx-community--Qwen3.5-4B-OptiQ-4bit/config.json"))) as? [String: Any]
        ))
        XCTAssertLessThan(optiq4B.cacheBytesPerToken, plain.cacheBytesPerToken)
        guard case .fits(let tokens, _) = MemoryMath.contextCap(optiq4B, budget: Self.thisMac.bytes) else {
            return XCTFail("the 4B should fit")
        }
        XCTAssertEqual(tokens, MemoryMath.contextCeiling, "the 4B fits the full 64K ceiling")
    }

    /// Gemma 4 12B fits this Mac, with a smaller cap: 9 GB of weights leave
    /// little room, and its global layers have their own head size.
    func testGemma4_12BFitsWithASmallerCap() throws {
        let spec = try Self.spec("mlx-community--gemma-4-12B-it-qat-OptiQ-4bit")
        XCTAssertGreaterThan(spec.fixedCacheBytes, 0, "sliding layers are counted at their window")
        guard case .fits(let tokens, let reservation) = MemoryMath.contextCap(spec, budget: Self.thisMac.bytes) else {
            return XCTFail("Gemma 4 12B should fit this Mac's budget alone")
        }
        XCTAssertGreaterThanOrEqual(tokens, MemoryMath.minimumUsefulContext)
        XCTAssertLessThanOrEqual(tokens, MemoryMath.contextCeiling)
        XCTAssertEqual(tokens % 256, 0)
        XCTAssertLessThanOrEqual(reservation + MemoryMath.defaultEngineOverhead, Self.thisMac.bytes)
    }

    /// The 27B row is too big for a 16 GB Mac, with its numbers.
    func testQwen38_27BIsTooBigForThisMac() throws {
        let spec = try Self.spec("mlx-community--Qwen3.8-27B-OptiQ-4bit")
        guard case .tooBig(let needed, let budget) = MemoryMath.contextCap(spec, budget: Self.thisMac.bytes) else {
            return XCTFail("the 27B shouldn't fit 11.84 GB")
        }
        XCTAssertEqual(budget, 11_840_000_000)
        XCTAssertGreaterThan(needed, 20_000_000_000)
    }

    /// The 27B fits a 36 GB Mac (the planned Mac mini or Studio).
    func testQwen38_27BFitsA36GBMac() throws {
        let spec = try Self.spec("mlx-community--Qwen3.8-27B-OptiQ-4bit")
        let mini = MemoryBudget(gpuWorkingSetLimit: 36 * 1_073_741_824 * 74 / 100, physicalMemory: 36 * 1_073_741_824, reserve: 3_000_000_000)
        guard case .fits = MemoryMath.contextCap(spec, budget: mini.bytes) else { return XCTFail("should fit 36 GB") }
    }

    /// A cap never shrinks because something else is loaded: it depends only
    /// on the model and the budget.
    func testCapDependsOnlyOnModelAndBudget() throws {
        let spec = try Self.spec("mlx-community--Qwen3.5-9B-4bit")
        let a = MemoryMath.contextCap(spec, budget: 11_840_000_000)
        let b = MemoryMath.contextCap(spec, budget: 11_840_000_000)
        XCTAssertEqual(a, b)
    }

    /// A partly allocated optiq reservation alongside Apple's: each engine
    /// counts as the larger of its commitment and its measurement, and what's
    /// still to come is the commitment minus the measurement.
    func testPartlyAllocatedOptiqAlongsideApple() {
        var ledger = Ledger()
        ledger.add(LedgerEntry(modelID: "optiq-model", engine: .optiq, reservation: 6_000_000_000))
        ledger.add(LedgerEntry(modelID: "apple/on-device", engine: .apple, reservation: MemoryMath.appleReservation))
        ledger.measured[.optiq] = 4_000_000_000

        XCTAssertEqual(ledger.counted(.optiq), 6_500_000_000)
        XCTAssertEqual(ledger.counted(.apple), 2_200_000_000)
        XCTAssertEqual(ledger.totalCounted(), 8_700_000_000)
        // Apple's 2.2 GB is still to come until its first answer (M5 review).
        XCTAssertEqual(ledger.stillToCome(), 2_500_000_000 + 2_200_000_000)
        ledger.measured[.apple] = MemoryMath.appleReservation   // as releaseApple records it
        XCTAssertEqual(ledger.stillToCome(), 2_500_000_000)

        // Measured above the commitment: the measurement wins.
        ledger.measured[.optiq] = 7_000_000_000
        XCTAssertEqual(ledger.counted(.optiq), 7_000_000_000)
        XCTAssertEqual(ledger.stillToCome(), 0)

        // The last model gone: the engine counts as nothing.
        ledger.remove("optiq-model")
        XCTAssertEqual(ledger.counted(.optiq), 0)
        XCTAssertNil(ledger.measured[.optiq])
    }

    /// Security review, 2026-11-15: a hostile config can't trap or overflow.
    func testHostileConfigNumbersNeverCrash() {
        let hostile: [String: Any] = [
            "num_hidden_layers": Int.max, "num_attention_heads": -3, "num_key_value_heads": Int.max,
            "head_dim": 1 << 40, "sliding_window": Int.max, "max_position_embeddings": -1,
            "layer_types": Array(repeating: "linear_attention", count: 10_000),
            "linear_num_value_heads": Int.max, "linear_key_head_dim": 1 << 30, "linear_value_head_dim": 1 << 30,
        ]
        var spec = ModelMemorySpec.cache(fromConfig: hostile)
        XCTAssertGreaterThanOrEqual(spec.cacheBytesPerToken, 0)
        XCTAssertLessThanOrEqual(spec.fixedCacheBytes, ModelMemorySpec.maxBytes)
        spec.weightBytes = ModelMemorySpec.maxBytes
        spec.cacheBytesPerToken = ModelMemorySpec.maxBytes
        XCTAssertEqual(MemoryMath.reservation(spec, context: 32_768), ModelMemorySpec.maxBytes)
        if case .fits = MemoryMath.contextCap(spec, budget: 11_840_000_000) { XCTFail("an absurd model can't fit") }
        XCTAssertEqual(ModelMemorySpec.saturatingBytes(.nan), ModelMemorySpec.maxBytes)
        XCTAssertEqual(ModelMemorySpec.saturatingBytes(-5), 0)
    }

    func testLabelsAreDecimalGB() {
        XCTAssertEqual(MemoryUnits.label(8_200_000_000), "8.2 GB")
        XCTAssertEqual(MemoryUnits.label(7_700_000_000), "7.7 GB")
    }
}

final class GateTests: XCTestCase {
    let budget: Int64 = 11_840_000_000
    let roomy = SystemConditions(spareBytes: 20_000_000_000, pressure: .normal)

    func request(_ id: String = "new", _ engine: EngineID = .omlx, gb: Double, replacing: Set<String> = []) -> GateRequest {
        GateRequest(modelID: id, engine: engine, reservation: Int64(gb * 1e9), replacing: replacing)
    }

    func testFits() {
        let v = Gate.evaluate(request(gb: 6), ledger: Ledger(), budget: budget, system: roomy, coldLoadInProgress: false)
        XCTAssertEqual(v, .admit)
    }

    func testOverBudgetOffersIdleModelsLeastRecentFirst() {
        var ledger = Ledger()
        ledger.add(LedgerEntry(modelID: "recent", engine: .omlx, reservation: 3_000_000_000, lastUsed: Date(timeIntervalSince1970: 200)))
        ledger.add(LedgerEntry(modelID: "old", engine: .omlx, reservation: 3_000_000_000, lastUsed: Date(timeIntervalSince1970: 100)))
        ledger.add(LedgerEntry(modelID: "working", engine: .omlx, reservation: 1_000_000_000, lastUsed: Date(timeIntervalSince1970: 50), busy: true))
        let v = Gate.evaluate(request(gb: 6), ledger: ledger, budget: budget, system: roomy, coldLoadInProgress: false)
        guard case .overBudget(let shortfall, let unloadable) = v else { return XCTFail("\(v)") }
        XCTAssertEqual(shortfall, 7_000_000_000 + 500_000_000 + 6_000_000_000 - budget)
        // Unloading "old" alone makes room, so only it is offered.
        XCTAssertEqual(unloadable, ["old"])

        // A bigger request needs both idle models gone; the busy one never is.
        guard case .overBudget(_, let both) = Gate.evaluate(request(gb: 9), ledger: ledger, budget: budget, system: roomy,
                                                            coldLoadInProgress: false) else { return XCTFail() }
        XCTAssertEqual(both, ["old", "recent"], "busy models are never offered")

        // When unloading every idle model wouldn't make room, none is offered
        // (running check, 2026-11-16: one was unloaded for nothing).
        var stuck = Ledger()
        stuck.add(LedgerEntry(modelID: "working", engine: .omlx, reservation: 9_000_000_000, lastUsed: Date(timeIntervalSince1970: 50), busy: true))
        stuck.add(LedgerEntry(modelID: "idle", engine: .omlx, reservation: 1_000_000_000, lastUsed: Date(timeIntervalSince1970: 60)))
        guard case .overBudget(_, let none) = Gate.evaluate(request(gb: 6), ledger: stuck, budget: budget, system: roomy,
                                                            coldLoadInProgress: false) else { return XCTFail() }
        XCTAssertEqual(none, [])
    }

    func testOtherAppsCountsWhatsStillToCome() {
        var ledger = Ledger()
        ledger.add(LedgerEntry(modelID: "a", engine: .optiq, reservation: 3_000_000_000))
        ledger.measured[.optiq] = 1_500_000_000      // 2 GB still to come
        let tight = SystemConditions(spareBytes: 8_000_000_000, pressure: .normal)
        let v = Gate.evaluate(request(gb: 6), ledger: ledger, budget: budget, system: tight, coldLoadInProgress: false)
        XCTAssertEqual(v, .otherApps(needed: 6_500_000_000 + 2_000_000_000, spare: 8_000_000_000))

        // "Load anyway" overrides check 2.
        let anyway = Gate.evaluate(request(gb: 6), ledger: ledger, budget: budget, system: tight, coldLoadInProgress: false, loadAnyway: true)
        XCTAssertEqual(anyway, .admit)
    }

    func testPressure() {
        let warning = SystemConditions(spareBytes: 20_000_000_000, pressure: .warning)
        XCTAssertEqual(Gate.evaluate(request(gb: 1), ledger: Ledger(), budget: budget, system: warning, coldLoadInProgress: false), .pressureWarning)
        XCTAssertEqual(Gate.evaluate(request(gb: 1), ledger: Ledger(), budget: budget, system: warning, coldLoadInProgress: false, loadAnyway: true), .admit)

        let critical = SystemConditions(spareBytes: 20_000_000_000, pressure: .critical)
        XCTAssertEqual(Gate.evaluate(request(gb: 1), ledger: Ledger(), budget: budget, system: critical, coldLoadInProgress: false, loadAnyway: true), .pressureCritical, "nothing overrides critical")
    }

    /// An optiq swap is weighed as if the old model were already gone.
    func testOptiqSwapGoesAheadWhenTheNewModelFitsOnceTheOldIsGone() {
        var ledger = Ledger()
        ledger.add(LedgerEntry(modelID: "A", engine: .optiq, reservation: 7_000_000_000))
        ledger.measured[.optiq] = 7_200_000_000
        let swap = request("B", .optiq, gb: 7, replacing: ["A"])
        XCTAssertEqual(Gate.evaluate(swap, ledger: ledger, budget: budget, system: roomy, coldLoadInProgress: false), .admit)

        // Without the swap, the same load would be over budget.
        let alongside = request("B", .optiq, gb: 7)
        guard case .overBudget = Gate.evaluate(alongside, ledger: ledger, budget: budget, system: roomy, coldLoadInProgress: false) else {
            return XCTFail("loading alongside should be over budget")
        }
    }

    func testOneColdLoadAtATime() {
        XCTAssertEqual(Gate.evaluate(request(gb: 1), ledger: Ledger(), budget: budget, system: roomy, coldLoadInProgress: true), .coldLoadInProgress)
    }

    func testPolicyAsksOrActsOnDontAskAgain() {
        let over = GateVerdict.overBudget(shortfall: 1, unloadable: ["old", "recent"])
        XCTAssertEqual(GatePolicy.action(for: over, askBeforeLoading: true), .ask(over))
        XCTAssertEqual(GatePolicy.action(for: over, askBeforeLoading: false), .unloadThenRecheck(["old", "recent"]))
        if case .fail = GatePolicy.action(for: .overBudget(shortfall: 1, unloadable: []), askBeforeLoading: false) {} else {
            XCTFail("nothing to unload should fail")
        }
        let others = GateVerdict.otherApps(needed: 2, spare: 1)
        XCTAssertEqual(GatePolicy.action(for: others, askBeforeLoading: false), .loadAnywayWithNotice)
        if case .fail = GatePolicy.action(for: .pressureCritical, askBeforeLoading: false) {} else { XCTFail() }
        XCTAssertEqual(GatePolicy.action(for: .coldLoadInProgress, askBeforeLoading: true), .wait)
    }
}
