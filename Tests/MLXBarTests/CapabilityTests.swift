// SPDX-License-Identifier: Apache-2.0
//
// Tests for reading capabilities out of model metadata.
//
// Two layers here. The first builds synthetic model folders so each parsing
// rule can be isolated. The second reads the *real* models in the configured
// model folder and asserts the facts this app now claims about them — that
// layer is what catches a metadata convention changing under us, which no
// amount of synthetic fixture testing would.

import MLXBarCore
import XCTest
@testable import MLXBar

final class CapabilityParsingTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = TestTemp.dir
            .appendingPathComponent("optiqbar-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func makeModel(_ name: String, files: [String: String]) throws -> URL {
        let dir = root.appendingPathComponent("pub").appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 64)
            .write(to: dir.appendingPathComponent("model.safetensors"))
        for (file, contents) in files {
            try contents.write(
                to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8
            )
        }
        return dir
    }

    private func scanOne() throws -> DiscoveredModel {
        try XCTUnwrap(ModelDiscovery.scan(root: root).first)
    }

    // MARK: Quantization

    /// The headline fix: config.json says `bits: 4`, but an OptiQ conversion
    /// promotes sensitive layers to 8-bit. Reporting "4-bit" understates a
    /// 5.2 bpw model by a full bit.
    func testAchievedBPWWinsOverScalarBits() throws {
        try makeModel("mixed", files: [
            "config.json": #"{"model_type":"qwen3_5","quantization":{"bits":4,"group_size":64}}"#,
            "optiq_metadata.json": #"{"method":"optiq_mixed_precision","target_bpw":5.0,"achieved_bpw":5.209,"n_high_bits":132,"n_low_bits":116,"base_model":"Qwen/Qwen3.5-9B"}"#,
        ])
        let model = try scanOne()

        XCTAssertEqual(model.quant.scalarBits, 4)
        XCTAssertEqual(model.quant.achievedBPW ?? 0, 5.209, accuracy: 0.001)
        XCTAssertTrue(model.quant.isMixedPrecision)
        XCTAssertEqual(model.quant.label, "5.2 bpw")
        XCTAssertTrue(model.capabilityTags.contains("5.2 bpw"))
        XCTAssertFalse(model.capabilityTags.contains("4-bit"))
    }

    /// A model with no OptiQ metadata is genuinely uniform — keep the plain bits.
    func testUniformQuantFallsBackToScalarBits() throws {
        try makeModel("uniform", files: [
            "config.json": #"{"model_type":"qwen3_vl","quantization":{"bits":8,"group_size":64}}"#,
        ])
        let model = try scanOne()

        XCTAssertFalse(model.quant.isMixedPrecision)
        XCTAssertEqual(model.quant.label, "8-bit")
    }

    /// Two models a quarter-bit apart must not print the same label — the
    /// reason this uses %.1f rather than %g.
    func testNearbyBPWValuesRenderDistinctly() {
        func label(_ bpw: Double) -> String? {
            QuantProfile(scalarBits: 4, targetBPW: nil, achievedBPW: bpw,
                         highBitLayers: nil, lowBitLayers: nil, baseModel: nil).label
        }
        XCTAssertEqual(label(5.001), "5.0 bpw")
        XCTAssertEqual(label(4.769), "4.8 bpw")
        XCTAssertEqual(label(5.245), "5.2 bpw")
        XCTAssertNotEqual(label(5.001), label(4.769))
    }

    // MARK: KV plan

    /// kv_config.json is a flat list of per-layer entries, not a dict.
    func testKVPlanParsesListFormAndAverages() throws {
        try makeModel("kv", files: [
            "config.json": #"{"model_type":"qwen3_5"}"#,
            "kv_config.json": #"[{"layer_idx":3,"bits":4,"group_size":64},{"layer_idx":7,"bits":4,"group_size":64},{"layer_idx":11,"bits":8,"group_size":64},{"layer_idx":15,"bits":4,"group_size":64}]"#,
        ])
        let plan = try XCTUnwrap(scanOne().kvPlan)

        XCTAssertEqual(plan.layerCount, 4)
        XCTAssertEqual(plan.averageBits, 5.0, accuracy: 0.001)   // (4+4+8+4)/4
        XCTAssertEqual(plan.histogram, [4: 3, 8: 1])
        XCTAssertEqual(plan.label, "KV 5.0-bit")
    }

    func testAbsentKVConfigMeansNoPlan() throws {
        try makeModel("nokv", files: ["config.json": #"{"model_type":"gemma4_unified"}"#])
        let model = try scanOne()
        XCTAssertNil(model.kvPlan)
        XCTAssertFalse(model.hasKVConfig)
    }

    /// A malformed plan must degrade to "no plan" rather than a bogus average
    /// that would then be shown as fact.
    func testUnparseableKVConfigYieldsNoPlan() throws {
        try makeModel("badkv", files: [
            "config.json": #"{"model_type":"qwen3_5"}"#,
            "kv_config.json": "not json",
        ])
        XCTAssertNil(try scanOne().kvPlan)
    }

    // MARK: MoE

    func testMoEDetectedFromTextConfig() throws {
        try makeModel("moe", files: [
            "config.json": #"{"model_type":"gemma4","text_config":{"num_experts":128,"enable_moe_block":true}}"#,
        ])
        let moe = try XCTUnwrap(scanOne().moe)
        XCTAssertEqual(moe.experts, 128)
        XCTAssertEqual(moe.label, "MoE ×128")
    }

    func testDenseModelHasNoMoEProfile() throws {
        try makeModel("dense", files: [
            "config.json": #"{"model_type":"gemma4_unified","text_config":{"enable_moe_block":false}}"#,
        ])
        XCTAssertNil(try scanOne().moe)
    }

    // MARK: Attention

    /// The Qwen hybrids are mostly linear-attention layers, which hold no KV
    /// cache — that is why their KV plan covers a fraction of the layers.
    func testAttentionProfileCountsCachedLayers() throws {
        let types = Array(repeating: #""linear_attention""#, count: 24)
            + Array(repeating: #""full_attention""#, count: 8)
        try makeModel("hybrid", files: [
            "config.json": #"{"model_type":"qwen3_5","text_config":{"layer_types":[\#(types.joined(separator: ","))]}}"#,
        ])
        let attention = try scanOne().attention

        XCTAssertEqual(attention.totalLayers, 32)
        XCTAssertEqual(attention.cachedLayers, 8, "linear-attention layers must not count as cached")
        XCTAssertEqual(attention.summary, "24 linear + 8 full")
    }

    func testAttentionFallsBackToLayerCountWhenTypesAbsent() throws {
        try makeModel("plain", files: [
            "config.json": #"{"model_type":"llama","text_config":{"num_hidden_layers":16}}"#,
        ])
        let attention = try scanOne().attention
        XCTAssertEqual(attention.totalLayers, 16)
        XCTAssertEqual(attention.cachedLayers, 16)
    }

    // MARK: Audio

    /// Gemma 4 12B declares an audio encoder that OptiQ has no serving path
    /// for. Claiming it as a capability would advertise something unreachable.
    func testDeclaredAudioIsNotReportedAsServable() throws {
        try makeModel("audio", files: [
            "config.json": #"{"model_type":"gemma4_unified","audio_config":{"audio_embed_dim":640,"model_type":"gemma4_unified_audio"}}"#,
        ])
        let model = try scanOne()

        XCTAssertEqual(model.audio, .declaredNotServable)
        XCTAssertTrue(model.audio.isDeclared)
        XCTAssertFalse(model.capabilityTags.contains("Audio"))
    }

    /// `audio_config: null` is the 26B's shape — a key present but empty is
    /// not a declaration.
    func testNullAudioConfigIsAbsent() throws {
        try makeModel("noaudio", files: [
            "config.json": #"{"model_type":"gemma4","audio_config":null}"#,
        ])
        XCTAssertEqual(try scanOne().audio, .absent)
    }

    // MARK: Template features

    func testTemplateFeatureDetection() {
        let withBoth = TemplateFeatures.detect(
            template: "{%- if tools %}...{%- endif %}{{ enable_thinking }}"
        )
        XCTAssertTrue(withBoth.toolCalling)
        XCTAssertTrue(withBoth.thinking)

        // A template that merely strips <think> tags from history does not
        // support toggling thinking per request.
        let stripsOnly = TemplateFeatures.detect(template: "{{ content.split('</think>')[-1] }}")
        XCTAssertFalse(stripsOnly.thinking)
        XCTAssertFalse(stripsOnly.toolCalling)
    }

    func testTemplateFeaturesReadFromDisk() throws {
        try makeModel("tpl", files: [
            "config.json": #"{"model_type":"qwen3_5"}"#,
            "chat_template.jinja": "{%- if tools %}x{%- endif %}{{ enable_thinking }}",
        ])
        let model = try scanOne()
        XCTAssertTrue(model.template.toolCalling)
        XCTAssertTrue(model.template.thinking)
    }
}

// MARK: - Against the real models

/// Asserts what this app now claims about the four OptiQ chat models actually
/// in the model folder. Skips cleanly on a machine that doesn't have them.
final class RealModelCapabilityTests: XCTestCase {
    private var models: [String: DiscoveredModel] = [:]

    override func setUpWithError() throws {
        // Read-only: LM Studio's folder, or MLXBAR_REAL_MODELS_DIR.
        let root = URL(fileURLWithPath: AppPaths.expandTilde(
            ProcessInfo.processInfo.environment["MLXBAR_REAL_MODELS_DIR"] ?? "~/.lmstudio/models"
        ))
        try XCTSkipUnless(FileManager.default.fileExists(atPath: root.path), "no model folder")
        let found = ModelDiscovery.scan(root: root)
        try XCTSkipIf(found.isEmpty, "no models discovered")
        models = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
    }

    private func model(_ id: String) throws -> DiscoveredModel {
        guard let m = models[id] else { throw XCTSkip("\(id) not installed") }
        return m
    }

    func testQwen35_9B() throws {
        let m = try model("mlx-community/Qwen3.5-9B-OptiQ-4bit")
        XCTAssertTrue(m.hasMTP, "9B should have an MTP head")
        XCTAssertTrue(m.hasVision)
        XCTAssertEqual(m.audio, .absent)
        XCTAssertNil(m.moe, "9B is dense")
        XCTAssertEqual(m.quant.achievedBPW ?? 0, 5.209, accuracy: 0.01)
        let kv = try XCTUnwrap(m.kvPlan)
        XCTAssertEqual(kv.layerCount, 8, "KV plan covers only the full-attention layers")
        XCTAssertEqual(m.attention.cachedLayers, 8)
        XCTAssertEqual(m.attention.totalLayers, 32)
        XCTAssertTrue(m.template.toolCalling)
        XCTAssertTrue(m.template.thinking)
    }

    func testQwen36_27B() throws {
        let m = try model("mlx-community/Qwen3.6-27B-OptiQ-4bit")
        XCTAssertTrue(m.hasMTP)
        XCTAssertTrue(m.hasVision)
        XCTAssertNil(m.moe)
        // The one model targeted at 4.5 bpw rather than 5.0 — a uniform
        // "4-bit" label would have hidden that it differs from the others.
        XCTAssertEqual(m.quant.targetBPW ?? 0, 4.5, accuracy: 0.01)
        XCTAssertEqual(m.quant.achievedBPW ?? 0, 4.769, accuracy: 0.01)
        XCTAssertEqual(m.quant.label, "4.8 bpw")
        XCTAssertEqual(try XCTUnwrap(m.kvPlan).layerCount, 16)
    }

    func testGemma4_12B() throws {
        let m = try model("mlx-community/gemma-4-12B-it-qat-OptiQ-4bit")
        XCTAssertFalse(m.hasMTP, "Gemma has no MTP head — it uses a drafter model")
        XCTAssertTrue(m.hasVision)
        XCTAssertNil(m.kvPlan, "12B ships no kv_config.json, so it serves fp16 KV")
        XCTAssertNil(m.moe, "12B is dense")
        XCTAssertEqual(m.audio, .declaredNotServable,
                       "12B declares an audio encoder OptiQ cannot serve")
        XCTAssertEqual(m.attention.slidingWindow, 1024)
        XCTAssertTrue(m.template.thinking)
    }

    func testGemma4_26B() throws {
        let m = try model("mlx-community/gemma-4-26B-A4B-it-OptiQ-4bit")
        XCTAssertFalse(m.hasMTP)
        XCTAssertTrue(m.hasVision)
        XCTAssertEqual(m.audio, .absent, "26B sets audio_config to null")
        let moe = try XCTUnwrap(m.moe, "26B is a 128-expert MoE")
        XCTAssertEqual(moe.experts, 128)
        let kv = try XCTUnwrap(m.kvPlan)
        XCTAssertEqual(kv.layerCount, 30, "26B's plan covers every layer")
        XCTAssertEqual(m.attention.slidingWindow, 1024)
    }

    /// Every OptiQ chat model must report an effective rate, never a bare
    /// scalar "4-bit" — that was the misleading label this work replaced.
    func testAllOptiQModelsReportEffectivePrecision() throws {
        let optiq = models.values.filter(\.isOptiQ)
        try XCTSkipIf(optiq.isEmpty, "no OptiQ models installed")
        for m in optiq {
            XCTAssertTrue(
                m.quant.isMixedPrecision,
                "\(m.id) has optiq_metadata.json but reported no achieved bpw"
            )
            XCTAssertTrue(
                m.quant.label?.hasSuffix("bpw") == true,
                "\(m.id) labelled \(m.quant.label ?? "nil"), expected a bpw figure"
            )
        }
    }
}
