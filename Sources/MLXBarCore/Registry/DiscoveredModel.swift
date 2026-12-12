// SPDX-License-Identifier: Apache-2.0
//
// A model directory found on disk, plus the facts LaunchPlan needs to derive
// serve flags from it and the UI needs to describe it.
//
// Not derived from oMLX: its model metadata arrives as JSON from the Python
// server's /admin/api/models, backed by omlx/model_discovery.py. Nothing
// equivalent exists behind `optiq serve`, so this is read straight off disk.

import Foundation
public struct DiscoveredModel: Identifiable, Hashable, Codable, Sendable {
    /// `<publisher>/<repo>` — the same shape HuggingFace and LM Studio use,
    /// and what clients will send as the request `model` field.
    public let id: String
    public let publisher: String
    public let name: String
    public let path: URL

    /// Sum of `*.safetensors`. A decent proxy for resident RAM, though KV
    /// cache and activations push actual usage above it.
    public let weightsBytes: Int64

    // MARK: Capabilities that map to a serve flag

    /// `mtp.safetensors` present → the model has an MTP head and can take
    /// `--mtp` speculative decoding.
    public let hasMTP: Bool
    /// Parsed `kv_config.json` → `--kv-config`. nil when the file is absent,
    /// which means this model serves with an fp16 KV cache.
    public let kvPlan: KVPlanProfile?
    /// MoE layout, when the config declares experts → gates `--stream-experts`.
    public let moe: MoEProfile?

    // MARK: Capabilities OptiQ enables on its own

    /// `optiq_vision.safetensors` present → image+text serving, no flag needed.
    public let hasVision: Bool
    /// Declared vs actually servable — see AudioCapability.
    public let audio: AudioCapability
    /// Tool calling and thinking, as evidenced by the chat template.
    public let template: TemplateFeatures

    // MARK: Descriptive

    /// `optiq_metadata.json` present → produced by `optiq convert`.
    public let isOptiQ: Bool
    public let quant: QuantProfile
    public let attention: AttentionProfile
    public let modelType: String?
    public let nativeContext: Int?

    public init(
        id: String, publisher: String, name: String, path: URL, weightsBytes: Int64,
        hasMTP: Bool, kvPlan: KVPlanProfile?, moe: MoEProfile?, hasVision: Bool,
        audio: AudioCapability, template: TemplateFeatures, isOptiQ: Bool,
        quant: QuantProfile, attention: AttentionProfile, modelType: String?, nativeContext: Int?
    ) {
        self.id = id
        self.publisher = publisher
        self.name = name
        self.path = path
        self.weightsBytes = weightsBytes
        self.hasMTP = hasMTP
        self.kvPlan = kvPlan
        self.moe = moe
        self.hasVision = hasVision
        self.audio = audio
        self.template = template
        self.isOptiQ = isOptiQ
        self.quant = quant
        self.attention = attention
        self.modelType = modelType
        self.nativeContext = nativeContext
    }

    public var kvConfigURL: URL { path.appendingPathComponent("kv_config.json") }
    public var hasKVConfig: Bool { kvPlan != nil }

    public var weightsLabel: String {
        guard weightsBytes > 0 else { return "" }
        let f = ByteCountFormatter()
        f.allowedUnits = [.useGB, .useMB]
        f.countStyle = .file
        return f.string(fromByteCount: weightsBytes)
    }

    /// Chips shown under the model in the menu and the library list.
    ///
    /// Deliberately not everything this type knows. These are the five facts
    /// that change which model you'd pick — effective precision, whether it
    /// decodes speculatively, whether its KV cache is quantized, whether it
    /// sees images, and whether it's sparse. Tool calling and thinking are
    /// true of every OptiQ chat model here, so tagging them adds length
    /// without adding signal; they live in the detail screen instead.
    public var capabilityTags: [String] {
        var tags: [String] = []
        if let label = quant.label { tags.append(label) }
        if hasMTP { tags.append("MTP") }
        if let kvPlan { tags.append(kvPlan.label) }
        if hasVision { tags.append("Vision") }
        if let moe { tags.append(moe.label) }
        return tags
    }

    public var contextLabel: String? {
        guard let nativeContext, nativeContext > 0 else { return nil }
        if nativeContext >= 1024, nativeContext % 1024 == 0 {
            return "\(nativeContext / 1024)k ctx"
        }
        return "\(nativeContext) ctx"
    }
}
