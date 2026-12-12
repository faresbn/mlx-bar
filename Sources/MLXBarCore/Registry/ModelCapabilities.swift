// SPDX-License-Identifier: Apache-2.0
//
// What a model can actually do, read from its own metadata.
//
// Every value here comes from a file in the model folder — config.json,
// optiq_metadata.json, kv_config.json, chat_template.jinja — rather than from
// a hardcoded table keyed on the model's name. A capability the folder doesn't
// evidence is not claimed.
//
// The distinction that runs through this file is **declared vs servable**. A
// model can advertise a modality in its config that the serving stack has no
// front-end for; reporting the former as the latter would promise something
// the app cannot invoke. Audio is the live example — see `AudioCapability`.

import Foundation

// MARK: - Quantization

/// Effective precision of an OptiQ quant.
///
/// `config.json` reports a single `quantization.bits`, which for an OptiQ
/// model is only the *base* rate — the conversion raises sensitive layers to
/// 8-bit and leaves others at 4-bit, so the real figure is the achieved
/// bits-per-weight in `optiq_metadata.json`. Calling a 5.2 bpw model "4-bit"
/// understates both its size and its quality, which is why this type prefers
/// `achievedBPW` whenever it is present.
public struct QuantProfile: Hashable, Codable, Sendable {
    /// `quantization.bits` from config.json — the uniform base rate.
    public let scalarBits: Int?
    /// `target_bpw` the conversion aimed for.
    public let targetBPW: Double?
    /// `achieved_bpw` the conversion actually reached.
    public let achievedBPW: Double?
    /// Counts of layers promoted to high precision / left at low precision.
    public let highBitLayers: Int?
    public let lowBitLayers: Int?
    /// The model this was quantized from.
    public let baseModel: String?

    public init(
        scalarBits: Int?, targetBPW: Double?, achievedBPW: Double?,
        highBitLayers: Int?, lowBitLayers: Int?, baseModel: String?
    ) {
        self.scalarBits = scalarBits
        self.targetBPW = targetBPW
        self.achievedBPW = achievedBPW
        self.highBitLayers = highBitLayers
        self.lowBitLayers = lowBitLayers
        self.baseModel = baseModel
    }

    public static let unknown = QuantProfile(
        scalarBits: nil, targetBPW: nil, achievedBPW: nil,
        highBitLayers: nil, lowBitLayers: nil, baseModel: nil
    )

    /// True when OptiQ's mixed-precision pass produced this quant.
    public var isMixedPrecision: Bool { achievedBPW != nil }

    /// Short chip text: the effective rate for a mixed quant, the uniform rate
    /// otherwise.
    /// Fixed one decimal, not `%g`: significant-digit formatting renders
    /// 5.001 as "5" and 4.769 as "4.8", so two models a quarter-bit apart can
    /// print identically. The decimal is the whole point of the figure.
    public var label: String? {
        if let achievedBPW {
            return String(format: "%.1f bpw", achievedBPW)
        }
        if let scalarBits {
            return "\(scalarBits)-bit"
        }
        return nil
    }

    /// Long form for the detail screen.
    public var detail: String? {
        guard let achievedBPW else {
            return scalarBits.map { "Uniform \($0)-bit." }
        }
        var text = String(format: "Mixed precision, %.3f bits per weight", achievedBPW)
        if let targetBPW {
            text += String(format: " (target %.1f)", targetBPW)
        }
        if let high = highBitLayers, let low = lowBitLayers {
            text += ". \(high) tensors raised to high precision, \(low) left low."
        } else {
            text += "."
        }
        return text
    }
}

// MARK: - KV cache plan

/// A per-layer mixed-precision KV plan (`kv_config.json`).
///
/// The file is a flat list of `{layer_idx, bits, group_size}`. It covers only
/// the layers that actually hold a KV cache — on the Qwen hybrids that is just
/// the full-attention layers, because linear-attention layers have no cache to
/// quantize. So `layerCount` being well below the model's layer count is
/// normal, not a partial plan.
public struct KVPlanProfile: Hashable, Codable, Sendable {
    public let path: URL
    /// Number of layers the plan covers.
    public let layerCount: Int
    /// Mean bits across covered layers.
    public let averageBits: Double
    /// bits → how many layers use them.
    public let histogram: [Int: Int]

    public init(path: URL, layerCount: Int, averageBits: Double, histogram: [Int: Int]) {
        self.path = path
        self.layerCount = layerCount
        self.averageBits = averageBits
        self.histogram = histogram
    }

    public var label: String {
        String(format: "KV %.1f-bit", averageBits)
    }

    public var detail: String {
        let parts = histogram.sorted { $0.key < $1.key }
            .map { "\($0.value)×\($0.key)-bit" }
            .joined(separator: ", ")
        return String(
            format: "%d layers with a KV cache: %@ — %.2f bits average.",
            layerCount, parts, averageBits
        )
    }
}

// MARK: - Attention

/// Composition of attention layer types (`text_config.layer_types`).
///
/// Worth surfacing because it explains two things that otherwise look wrong:
/// why a KV plan covers a fraction of the layers (linear-attention layers have
/// no cache), and why a 262k-context model is affordable at all (most layers
/// are linear or sliding rather than full).
public struct AttentionProfile: Hashable, Codable, Sendable {
    /// layer type → count, e.g. `["linear_attention": 24, "full_attention": 8]`
    public let counts: [String: Int]
    /// `text_config.sliding_window`, when the model uses sliding attention.
    public let slidingWindow: Int?

    public init(counts: [String: Int], slidingWindow: Int?) {
        self.counts = counts
        self.slidingWindow = slidingWindow
    }

    public static let unknown = AttentionProfile(counts: [:], slidingWindow: nil)

    public var totalLayers: Int { counts.values.reduce(0, +) }

    /// Layers that hold a KV cache — everything except linear attention.
    public var cachedLayers: Int {
        counts.filter { !$0.key.contains("linear") }.values.reduce(0, +)
    }

    /// "24 linear + 8 full" — ordered most-common first so the dominant type
    /// leads.
    public var summary: String? {
        guard !counts.isEmpty else { return nil }
        return counts
            .sorted { ($0.value, $0.key) > ($1.value, $1.key) }
            .map { "\($0.value) \($0.key.replacingOccurrences(of: "_attention", with: ""))" }
            .joined(separator: " + ")
    }
}

// MARK: - Mixture of experts

public struct MoEProfile: Hashable, Codable, Sendable {
    public let experts: Int
    /// `num_experts_per_tok`, when the config states it.
    public let activePerToken: Int?

    public init(experts: Int, activePerToken: Int?) {
        self.experts = experts
        self.activePerToken = activePerToken
    }

    public var label: String { "MoE ×\(experts)" }

    public var detail: String {
        var text = "\(experts) experts"
        if let activePerToken { text += ", \(activePerToken) active per token" }
        return text + ". Expert weights can be streamed from SSD if they don't fit in RAM."
    }
}

// MARK: - Audio

/// Whether audio input is available — which is not the same question as
/// whether the model declares it.
///
/// Gemma 4 12B carries a populated `audio_config` and an
/// `embed_audio.embedding_projection` weight, but there is no audio encoder in
/// its weights and OptiQ's `gemma4_unified` serving front-end contains no
/// audio path at all. Tagging that model "Audio" would advertise something no
/// request can reach.
public enum AudioCapability: Hashable, Codable, Sendable {
    /// No `audio_config` in config.json.
    case absent
    /// The model declares audio, but OptiQ can't serve it for this model type.
    case declaredNotServable
    /// Declared and OptiQ has a serving front-end for it.
    case servable

    public var isDeclared: Bool { self != .absent }

    public var detail: String? {
        switch self {
        case .absent:
            return nil
        case .declaredNotServable:
            return "This model declares an audio encoder, but OptiQ has no audio input path for its architecture — audio requests cannot be served."
        case .servable:
            return "Audio input is available."
        }
    }

    /// Model types for which OptiQ ships an audio *serving* front-end.
    ///
    /// Empty, and verified so against mlx-optiq 0.4.6: `optiq/vlm/gemma4/`
    /// and `optiq/vlm/gemma4_unified/` both handle images only. An audio
    /// encoder exists in the vendored `optiq/vlm/_mlxvlm/models/gemma4/`, but
    /// nothing in the serving path reaches it. Add a model type here when that
    /// changes upstream.
    public static let optiqServingSupport: Set<String> = []

    public static func detect(audioConfigPresent: Bool, modelType: String?) -> AudioCapability {
        guard audioConfigPresent else { return .absent }
        guard let modelType, optiqServingSupport.contains(modelType) else {
            return .declaredNotServable
        }
        return .servable
    }
}

// MARK: - Chat template features

/// Capabilities evidenced by the model's own chat template.
///
/// Detected by looking for the constructs the template must contain to support
/// them: a `tools` block to render tool definitions, and an `enable_thinking`
/// parameter to gate a reasoning section. This is a read of the template, not
/// a claim about how well the model uses either.
public struct TemplateFeatures: Hashable, Codable, Sendable {
    public let toolCalling: Bool
    public let thinking: Bool

    public init(toolCalling: Bool, thinking: Bool) {
        self.toolCalling = toolCalling
        self.thinking = thinking
    }

    public static let none = TemplateFeatures(toolCalling: false, thinking: false)

    public static func detect(template: String) -> TemplateFeatures {
        TemplateFeatures(
            toolCalling: template.contains("tools"),
            // The kwarg is what mlx-lm toggles per request; a template merely
            // mentioning "think" may only be stripping tags from history.
            thinking: template.contains("enable_thinking")
        )
    }
}
