// SPDX-License-Identifier: Apache-2.0
//
// What a model costs in memory, worked out from its files (research §7).
//
// A model's reservation is:
//   weights          every weight file in its folder, side-cars included
// + cache per token  × the context mlx-bar allows it
// + fixed cache      the state of linear-attention layers, and sliding-window
//                    layers counted at their full window
// + 10% margin
//
// Everything is in bytes (plan §11, R23). Display uses decimal GB, labelled.

import Foundation

public struct ModelMemorySpec: Sendable, Equatable, Codable {
    /// Every weight file, side-cars (MTP head, vision tower) included.
    public var weightBytes: Int64
    /// Cache for one more token of context, across every full-attention layer.
    public var cacheBytesPerToken: Int64
    /// Cache that doesn't grow with context: linear-attention state, and
    /// sliding-window layers at their full window.
    public var fixedCacheBytes: Int64
    /// The model's own context limit, when its config states one.
    public var nativeContext: Int?
    /// Query heads in its full-attention layers, which set what processing a
    /// prompt costs while it runs (MemoryMath.prefillBytesPerToken); 0 when
    /// it has no full-attention layer.
    public var attentionHeads: Int

    public init(weightBytes: Int64, cacheBytesPerToken: Int64, fixedCacheBytes: Int64, nativeContext: Int?,
                attentionHeads: Int = 0) {
        self.weightBytes = weightBytes
        self.cacheBytesPerToken = cacheBytesPerToken
        self.fixedCacheBytes = fixedCacheBytes
        self.nativeContext = nativeContext
        self.attentionHeads = attentionHeads
    }
}

// MARK: - Reading a model folder

public enum ModelMemorySpecError: Error, Equatable, CustomStringConvertible {
    case noConfig(String)
    case noWeights(String)
    case unreadableConfig(String)

    public var description: String {
        switch self {
        case .noConfig(let p): "no config.json in \(p)"
        case .noWeights(let p): "no weight files in \(p)"
        case .unreadableConfig(let p): "config.json in \(p) couldn't be read"
        }
    }
}

extension ModelMemorySpec {
    static let weightExtensions: Set<String> = ["safetensors", "npz", "gguf", "bin"]

    /// Reads `config.json`, `kv_config.json` and the weight files' sizes.
    /// Links are followed to the real files (Hugging Face cache layouts link
    /// every file), so a link's own few bytes are never counted.
    /// `useKVConfig` is false when the model's settings switch its quantized
    /// cache off: the engine then keeps a 16-bit cache, which is what's
    /// reserved (consultation 7).
    public static func read(modelDirectory dir: URL, useKVConfig: Bool = true) throws -> ModelMemorySpec {
        let fm = FileManager.default
        let configURL = dir.appendingPathComponent("config.json")
        guard let data = fm.contents(atPath: configURL.path) else { throw ModelMemorySpecError.noConfig(dir.path) }
        guard let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw ModelMemorySpecError.unreadableConfig(dir.path)
        }

        let kvPlan = useKVConfig
            ? fm.contents(atPath: dir.appendingPathComponent("kv_config.json").path).flatMap(kvPlan(fromJSON:))
            : nil

        // The folder's weight files, and optiq's side-cars (MTP, vision) in
        // its `optiq/` folder, which the engine loads too (consultation 7).
        var weights: Int64 = 0
        for folder in [dir, dir.appendingPathComponent("optiq", isDirectory: true)] {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where weightExtensions.contains((name as NSString).pathExtension.lowercased()) {
                // `.bin` is only a weight file under the usual PyTorch names.
                if name.hasSuffix(".bin"), !name.hasPrefix("pytorch_model") { continue }
                let real = folder.appendingPathComponent(name).resolvingSymlinksInPath()
                if let size = (try? fm.attributesOfItem(atPath: real.path)[.size]) as? NSNumber {
                    weights += size.int64Value
                }
            }
        }
        guard weights > 0 else { throw ModelMemorySpecError.noWeights(dir.path) }

        var spec = cache(fromConfig: config, kvPlan: kvPlan)
        spec.weightBytes = weights
        return spec
    }

    static let maxConfigValue = 1 << 24
    static let maxLayers = 4_096
    /// No real figure comes near this (1 EB). Clamping here keeps sums of a
    /// few of them inside Int64.
    public static let maxBytes: Int64 = 1_000_000_000_000_000_000

    /// A byte count from floating-point arithmetic: never negative, never
    /// past `maxBytes`, and NaN or infinity counted as `maxBytes`.
    public static func saturatingBytes(_ value: Double) -> Int64 {
        guard value.isFinite else { return maxBytes }
        if value <= 0 { return 0 }
        return value >= Double(maxBytes) ? maxBytes : Int64(value.rounded(.up))
    }

    /// A `kv_config.json` as bytes per cached element, by layer index.
    public static func kvPlan(fromJSON data: Data) -> [Int: Double]? {
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        var plan: [Int: Double] = [:]
        for row in rows {
            guard let idx = row["layer_idx"] as? Int, let bits = row["bits"] as? Int, (1...32).contains(bits) else { continue }
            plan[idx] = bytesPerElement(bits: bits, groupSize: row["group_size"] as? Int ?? 64)
        }
        return plan
    }

    /// Bytes per cached element at a quantisation: the values, plus a 16-bit
    /// scale and bias per group, as MLX stores quantised arrays.
    static func bytesPerElement(bits: Int, groupSize: Int) -> Double {
        guard bits < 16 else { return 2 }
        return Double(bits) / 8 + 4 / Double(max(groupSize, 1))
    }

    /// The cache part of a spec, from a config. Weights are left at 0.
    ///
    /// - Full attention: keys and values, `2 × kv_heads × head_dim` elements
    ///   per layer per token (Gemma 4's global layers use their own
    ///   `num_global_key_value_heads` and `global_head_dim`), at the layer's
    ///   `kv_config.json` bits, else 16.
    /// - Sliding-window attention: the same per token, but counted once at
    ///   the full window, as fixed cache (an upper bound below the window).
    /// - Linear attention (Qwen3.5's gated delta net): a recurrent state of
    ///   `value_heads × key_dim × value_dim` plus a short convolution state,
    ///   counted at 32-bit, fixed.
    public static func cache(fromConfig config: [String: Any], kvPlan: [Int: Double]? = nil) -> ModelMemorySpec {
        let text = (config["text_config"] as? [String: Any]) ?? (config["llm_config"] as? [String: Any]) ?? config

        // A config is untrusted input. Numbers outside a sane range are
        // ignored rather than allowed to trap or overflow.
        func int(_ key: String) -> Int? {
            guard let v = (text[key] as? Int) ?? (config[key] as? Int), (0...maxConfigValue).contains(v) else { return nil }
            return v
        }

        let layers = min(int("num_hidden_layers") ?? 0, maxLayers)
        let heads = int("num_attention_heads") ?? 1
        let kvHeads = int("num_key_value_heads") ?? heads
        let headDim = int("head_dim") ?? ((int("hidden_size") ?? 0) / max(heads, 1))
        let window = int("sliding_window")

        // Which kind each layer is.
        var types: [String] = Array(((text["layer_types"] as? [String]) ?? []).prefix(maxLayers))
        if types.count != layers {
            if let interval = int("full_attention_interval"), interval > 0, text["linear_num_value_heads"] != nil {
                types = (0..<layers).map { ($0 + 1) % interval == 0 ? "full_attention" : "linear_attention" }
            } else {
                types = Array(repeating: "full_attention", count: layers)
            }
        }

        let elementsPerTokenPerLayer = 2 * Double(kvHeads) * Double(headDim)
        // Gemma 4's full-attention ("global") layers have their own head size
        // and key-value heads; its sliding layers use the ordinary ones.
        let globalElements = 2 * Double(int("num_global_key_value_heads") ?? kvHeads) * Double(int("global_head_dim") ?? headDim)
        var perToken = 0.0
        var fixed = 0.0

        for (idx, type) in types.enumerated() {
            let bpe = kvPlan?[idx] ?? 2
            switch type {
            case "linear_attention":
                let vHeads = int("linear_num_value_heads") ?? 0
                let kDim = int("linear_key_head_dim") ?? 0
                let vDim = int("linear_value_head_dim") ?? 0
                let kHeads = int("linear_num_key_heads") ?? 0
                let conv = int("linear_conv_kernel_dim") ?? 4
                let recurrent = Double(vHeads) * Double(kDim) * Double(vDim) * 4
                let convState = Double(max(conv - 1, 0)) * (2 * Double(kHeads) * Double(kDim) + Double(vHeads) * Double(vDim)) * 4
                fixed += recurrent + convState
            case "sliding_attention" where window != nil:
                fixed += elementsPerTokenPerLayer * bpe * Double(min(window!, maxConfigValue))
            default:
                perToken += globalElements * bpe
            }
        }

        let native = int("max_position_embeddings")
        return ModelMemorySpec(
            weightBytes: 0,
            cacheBytesPerToken: saturatingBytes(perToken),
            fixedCacheBytes: saturatingBytes(fixed),
            nativeContext: native,
            attentionHeads: perToken > 0 ? heads : 0
        )
    }
}
