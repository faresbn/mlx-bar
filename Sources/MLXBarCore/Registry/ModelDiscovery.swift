// SPDX-License-Identifier: Apache-2.0
//
// The simple view of model folders: scan `<root>/<publisher>/<repo>/` and
// return the ones that are ready to load, as `DiscoveredModel`s.
//
// The registry (`ModelRegistry`) is the full view: every layout, every
// source, flags for empty, broken and incomplete copies, categories and
// engine bindings. This stays for the app's current menu and the live tests;
// both read through the same `FolderInspector`, so a folder this lists is one
// the registry calls ready. Sizes follow links to the real files.

import Foundation

public enum ModelDiscovery {
    /// Cheap fingerprint of the tree's shape: the root's modification date
    /// plus each publisher directory's.
    ///
    /// A full scan opens and parses one `config.json` per model, and it runs
    /// on every menu open. Comparing signatures first means that cost is paid
    /// only when something actually changed on disk. Publisher directories are
    /// included because adding a model under an existing publisher does not
    /// touch the root's mtime.
    ///
    /// This intentionally does not notice a model's *contents* changing — a
    /// re-quantized model in place keeps its stale size until the next real
    /// change or an explicit Rescan. That trade is worth it: the alternative
    /// is stat-ing every file in every model on every menu open.
    public static func signature(root: URL) -> String {
        let fm = FileManager.default
        func stamp(_ url: URL) -> String {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            return "\(url.lastPathComponent):\(date?.timeIntervalSince1970 ?? -1)"
        }

        var parts = [stamp(root)]
        if let publishers = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            parts.append(contentsOf: publishers.filter(isDirectory).sorted {
                $0.lastPathComponent < $1.lastPathComponent
            }.map(stamp))
        }
        return parts.joined(separator: "|")
    }

    /// Scans two levels deep and returns the ready models, sorted by id.
    /// Errors are swallowed per entry: one unreadable folder shouldn't blank
    /// the whole menu.
    public static func scan(root: URL) -> [DiscoveredModel] {
        let rootPath = root.path
        var found: [DiscoveredModel] = []
        for publisher in RegistryFiles.entries(rootPath) where !publisher.hasPrefix(".") {
            let publisherPath = RegistryFiles.join(rootPath, publisher)
            guard RegistryFiles.isDirectory(publisherPath) else { continue }
            for repo in RegistryFiles.entries(publisherPath) where !repo.hasPrefix(".") {
                let url = URL(fileURLWithPath: RegistryFiles.join(publisherPath, repo), isDirectory: true)
                guard RegistryFiles.isDirectory(url.path) else { continue }
                if let model = inspect(url, publisher: publisher) { found.append(model) }
            }
        }
        return found.sorted {
            $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }

    // MARK: - Single directory

    /// The model in `dir`, or nil unless it's ready to load (complete, with a
    /// config.json and safetensors weights).
    public static func inspect(_ dir: URL, publisher: String, now: Date = Date()) -> DiscoveredModel? {
        let name = dir.lastPathComponent
        let inspection = FolderInspector.inspect(dir.path, context: ModelInspectionContext(
            clientID: "\(publisher)/\(name)", publisher: publisher, name: name,
            now: now, incompleteWindow: RegistryTuning.incompleteWindow
        ))
        return inspection.health.isReady ? inspection.facts : nil
    }

    // MARK: - Capability readers

    /// Prefers OptiQ's achieved bits-per-weight over config.json's scalar
    /// `bits`, which is only the base rate for a mixed-precision quant.
    ///
    /// `optiq_metadata.json` is read with `JSONSerialization` like everything
    /// else — its `per_layer` map runs to hundreds of entries, but these files
    /// are a few hundred KB and discovery is gated on a directory signature,
    /// so it is not parsed on every menu open.
    static func readQuantProfile(
        config: [String: Any]?,
        metadataURL: URL,
        hasMetadata: Bool
    ) -> QuantProfile {
        var scalarBits: Int?
        if let quant = config?["quantization"] as? [String: Any] {
            scalarBits = quant["bits"] as? Int
        }

        guard hasMetadata, let meta = RegistryFiles.readJSONObject(metadataURL.path) else {
            return QuantProfile(
                scalarBits: scalarBits, targetBPW: nil, achievedBPW: nil,
                highBitLayers: nil, lowBitLayers: nil, baseModel: nil
            )
        }

        return QuantProfile(
            scalarBits: scalarBits,
            targetBPW: meta["target_bpw"] as? Double,
            achievedBPW: meta["achieved_bpw"] as? Double,
            highBitLayers: meta["n_high_bits"] as? Int,
            lowBitLayers: meta["n_low_bits"] as? Int,
            baseModel: meta["base_model"] as? String
        )
    }

    /// `kv_config.json` is a flat list of `{layer_idx, bits, group_size}`.
    static func readKVPlan(_ url: URL) -> KVPlanProfile? {
        guard let data = try? Data(contentsOf: url),
              let entries = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              !entries.isEmpty
        else { return nil }

        var histogram: [Int: Int] = [:]
        var total = 0
        for entry in entries {
            guard let bits = entry["bits"] as? Int, (1...32).contains(bits) else { continue }
            histogram[bits, default: 0] += 1
            total += bits
        }
        let counted = histogram.values.reduce(0, +)
        guard counted > 0 else { return nil }

        return KVPlanProfile(
            path: url,
            layerCount: counted,
            averageBits: Double(total) / Double(counted),
            histogram: histogram
        )
    }

    static func readMoE(_ textConfig: [String: Any]) -> MoEProfile? {
        // `num_local_experts` is the older key; both appear in the wild.
        let experts = (textConfig["num_experts"] as? Int)
            ?? (textConfig["num_local_experts"] as? Int)
        guard let experts, experts > 0 else { return nil }
        return MoEProfile(
            experts: experts,
            activePerToken: textConfig["num_experts_per_tok"] as? Int
        )
    }

    static func readAttention(_ textConfig: [String: Any]) -> AttentionProfile {
        let layerTypes = textConfig["layer_types"] as? [String] ?? []
        var counts: [String: Int] = [:]
        for type in layerTypes { counts[type, default: 0] += 1 }

        // Fall back to a uniform block when the config doesn't enumerate types.
        if counts.isEmpty, let layers = textConfig["num_hidden_layers"] as? Int, layers > 0 {
            counts["full_attention"] = layers
        }

        return AttentionProfile(
            counts: counts,
            slidingWindow: textConfig["sliding_window"] as? Int
        )
    }

    static func readTemplateFeatures(_ url: URL) -> TemplateFeatures {
        guard let template = try? String(contentsOf: url, encoding: .utf8) else {
            return .none
        }
        return TemplateFeatures.detect(template: template)
    }

    // MARK: - Helpers

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }
}
