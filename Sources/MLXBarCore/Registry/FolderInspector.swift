// SPDX-License-Identifier: Apache-2.0
//
// Reads one model folder: is it a usable model, what's in it, and the
// evidence its category is decided from. Reads only; follows links to the
// real files, so sizes are the real sizes (the link-size bug, research §11).
//
// The flags, in the order they're checked:
//   Incomplete  partial download files, or mlx-bar's receipt saying
//               "downloading", or (recently changed) shards still missing
//   Empty       no files
//   Broken      weights listed but missing, a cut-off shard, links to data
//               that's gone
//   Not sure    an adapter, GGUF or PyTorch weights, a config with no
//               weights, weights with no config, or neither
//   Ready       everything else
//
// "Recently" is `incompleteWindow` (10 minutes by default): a folder another
// app is still writing looks like a broken one for a while, so a folder
// changed that recently is marked incomplete instead, and checked again when
// it changes (plan §11, R24).

import CryptoKit
import Foundation

/// Evidence the category is decided from (research §6, models-and-hub §2).
struct ModelCategoryInputs: Codable, Hashable, Sendable {
    var architectures: [String] = []
    var modelType: String?
    var textModelType: String?
    /// A non-empty `vision_config` or `vit_config`, or an `mm_vision_tower`.
    var hasVisionConfig = false
    /// A non-empty `audio_config`.
    var hasAudioConfig = false
    /// Vision tensors in the weights, or an `optiq_vision.safetensors`.
    var visionWeights = false
    /// The `type` of each module in sentence-transformers' `modules.json`.
    var stModuleTypes: [String] = []
    var hasSTConfig = false
    /// `model_type` in `config_sentence_transformers.json` ("CrossEncoder").
    var stConfigModelType: String?
    /// From README front matter.
    var readmeBaseModels: [String] = []
    var readmePipelineTag: String?
    var readmeTags: [String] = []
    /// The folder or repo name.
    var name: String = ""
    var isOptiQ = false
}

struct FolderInspection: Codable, Hashable, Sendable {
    var health: ModelHealth
    /// Real bytes of the model's own (non-hidden) files.
    var sizeBytes: Int64
    /// Relative paths of the model's own files, for copying.
    var files: [String]
    /// Identities of the real weight files, sorted. Equal sets mean the same
    /// files reached by two paths.
    var weightIDs: [ModelFileID]
    /// Weight file sizes, sorted, for "looks like a copy of".
    var weightSizes: [Int64]
    var configHash: String?
    var newestModification: Date?
    var code: ModelCodeFinding?
    var inputs: ModelCategoryInputs
    /// Set only when ready.
    var facts: DiscoveredModel?
    /// The repo named in mlx-bar's own receipt, `mlx-bar.json`.
    var receiptRepo: String?
    /// Cheap summary of the folder's files (names, sizes, times). An
    /// unchanged fingerprint lets a rescan reuse this inspection.
    var fingerprint: String
}

struct ModelInspectionContext: Sendable {
    var clientID: String
    var publisher: String
    var name: String
    var now: Date
    var incompleteWindow: TimeInterval
    /// Partial files found outside the folder (a cache entry's blobs).
    var extraPartials: [String] = []
}

/// A model folder's code check, for the serving core (R3).
public enum ModelCodeCheck {
    /// The fingerprint of the code in the folder right now, or nil.
    public static func currentFingerprint(_ folder: URL) -> String? {
        FolderInspector.currentCodeFingerprint(folder.path)
    }
}

enum FolderInspector {
    static let partialSuffixes = [".incomplete", ".part", ".partial", ".download", ".crdownload", ".downloading"]
    static let receiptName = "mlx-bar.json"

    /// The fingerprint alone: a stat of every file, nothing opened.
    static func fingerprint(of root: String) -> String {
        fingerprint(RegistryFolderWalker.walk(root).files)
    }

    static func fingerprint(_ files: [RegistryWalkedFile]) -> String {
        var hasher = SHA256()
        for f in files {
            let line = "\(f.relativePath)|\(f.size)|\(f.modified?.timeIntervalSince1970 ?? -1)|\(f.isDangling)\n"
            hasher.update(data: Data(line.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The code a folder carries right now, read afresh with the registry's
    /// own check (R3): its fingerprint, or nil when it has none. Used just
    /// before a load, so code added since the last scan is caught (Fares,
    /// 2026-11-16, consultation 8).
    static func currentCodeFingerprint(_ root: String) -> String? {
        let walk = RegistryFolderWalker.walk(root)
        let config = RegistryFiles.readJSONObject(RegistryFiles.join(root, "config.json"))
        return codeFinding(root: root, files: walk.files, walkHitLimit: walk.hitLimit, config: config)?.fingerprint
    }

    static func inspect(_ root: String, context: ModelInspectionContext) -> FolderInspection {
        let walk = RegistryFolderWalker.walk(root)
        let all = walk.files
        let own = all.filter { !$0.isHidden }
        let byRel = Dictionary(own.map { ($0.relativePath, $0) }, uniquingKeysWith: { a, _ in a })
        let names = Set(own.map(\.relativePath))
        let newest = (all.compactMap(\.modified) + [RegistryFiles.statFollowing(root)?.modified].compactMap { $0 }).max()
        let recent = newest.map { context.now.timeIntervalSince($0) < context.incompleteWindow } ?? false
        let size = own.filter { $0.name != receiptName }.reduce(Int64(0)) { $0 + $1.size }

        var inspection = FolderInspection(
            health: .ready, sizeBytes: size, files: own.map(\.relativePath).filter { $0 != receiptName },
            weightIDs: [], weightSizes: [], configHash: nil, newestModification: newest,
            code: nil, inputs: ModelCategoryInputs(name: context.name), facts: nil,
            receiptRepo: nil, fingerprint: fingerprint(all)
        )

        // mlx-bar's own receipt (written by its downloads and copies).
        var receiptDownloading = false
        if names.contains(receiptName), let receipt = ModelReceipt.read(RegistryFiles.join(root, receiptName)) {
            inspection.receiptRepo = receipt.repo
            receiptDownloading = receipt.status == ModelReceipt.downloading
        }

        // 1. Partial downloads.
        let partials = all.filter { f in partialSuffixes.contains { f.name.hasSuffix($0) } }.map(\.relativePath)
            + context.extraPartials
        if !partials.isEmpty || receiptDownloading {
            let what = partials.isEmpty
                ? "mlx-bar's download of it hasn't finished."
                : "Still being downloaded: \(partials.count) partial file\(partials.count == 1 ? "" : "s") (\(partials.prefix(2).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")))."
            inspection.health = .incomplete(what)
            return inspection
        }

        // 2. Empty.
        if own.isEmpty {
            inspection.health = .empty
            return inspection
        }

        // Links to data that's gone.
        let dangling = own.filter(\.isDangling)
        let weights = own.filter { !$0.isDangling && $0.relativePath.hasSuffix(".safetensors") }
        inspection.weightIDs = weights.compactMap(\.id).sorted()
        inspection.weightSizes = weights.map(\.size).sorted()

        let configPath = RegistryFiles.join(root, "config.json")
        let hasConfig = byRel["config.json"].map { !$0.isDangling } ?? false
        let configData = hasConfig ? FileManager.default.contents(atPath: configPath) : nil
        let config = configData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        if let configData {
            inspection.configHash = SHA256.hash(data: configData).map { String(format: "%02x", $0) }.joined()
        }

        // Code (R3), read whatever the health turns out to be.
        inspection.code = codeFinding(root: root, files: all, walkHitLimit: walk.hitLimit, config: config)

        if !dangling.isEmpty {
            let shown = dangling.prefix(2).map(\.name).joined(separator: ", ")
            inspection.health = recent
                ? .incomplete("Some files aren't there yet (\(shown)).")
                : .broken("\(dangling.count) file\(dangling.count == 1 ? " points" : "s point") to data that isn't there (\(shown)).")
            return inspection
        }

        // 3. Not a model mlx-bar can read.
        if names.contains("adapter_config.json") && !hasConfig {
            inspection.health = .notSure("A LoRA adapter (adapter_config.json), not a whole model.")
            return inspection
        }
        let ggufs = own.filter { $0.relativePath.lowercased().hasSuffix(".gguf") }
        let torch = own.filter { [".bin", ".pt", ".pth"].contains(where: $0.relativePath.lowercased().hasSuffix) }
        if weights.isEmpty {
            if !ggufs.isEmpty {
                inspection.health = .notSure("GGUF weights (\(ggufs[0].name)), a format mlx-bar's engines don't run.")
            } else if !torch.isEmpty, hasConfig {
                inspection.health = .notSure("PyTorch weights (\(torch[0].name)), not MLX safetensors.")
            } else if hasConfig {
                inspection.health = recent
                    ? .incomplete("A config.json, and no weights yet.")
                    : .notSure("A config.json, but no weights.")
            } else {
                let shown = own.prefix(3).map(\.name).joined(separator: ", ")
                inspection.health = .notSure("Found \(shown)\(own.count > 3 ? " and \(own.count - 3) more" : ""), but no config.json or weights.")
            }
            return inspection
        }
        if !hasConfig {
            inspection.health = .notSure("Weights, but no config.json.")
            return inspection
        }
        guard let config else {
            inspection.health = .notSure("config.json can't be read.")
            return inspection
        }

        // 4. Broken: shards listed but missing, or cut off.
        let index = RegistryFiles.readJSONObject(RegistryFiles.join(root, "model.safetensors.index.json"))
        let weightMap = (index?["weight_map"] as? [String: String]) ?? [:]
        let presentNames = Set(own.map(\.name))
        let missing = Set(weightMap.values).filter { shard in
            // OptiQ indexes its sidecars as `optiq/…`; LM Studio keeps them
            // at the top of the folder. Either place counts.
            !(names.contains(shard) || presentNames.contains((shard as NSString).lastPathComponent))
        }.sorted()
        if !missing.isEmpty {
            let shown = missing.prefix(2).joined(separator: ", ")
            inspection.health = recent
                ? .incomplete("Still arriving: \(missing.count) listed weight file\(missing.count == 1 ? "" : "s") not there yet (\(shown)).")
                : .broken("Weights listed but missing: \(shown)\(missing.count > 2 ? " and \(missing.count - 2) more" : "").")
            return inspection
        }

        var tensorNames = Array(weightMap.keys)
        for w in weights {
            guard let real = w.realPath, let header = SafetensorsHeader.read(real) else { continue }
            if w.size < header.expectedFileSize {
                inspection.health = recent
                    ? .incomplete("\(w.name) is still being written.")
                    : .broken("\(w.name) is shorter than its header says: a cut-off download.")
                return inspection
            }
            if weightMap.isEmpty { tensorNames.append(contentsOf: header.tensorNames) }
        }

        // Ready. Gather the category evidence and the launch facts.
        inspection.inputs = categoryInputs(
            root: root, names: names, presentNames: presentNames, config: config,
            tensorNames: tensorNames, context: context
        )
        inspection.facts = facts(root: root, own: own, names: names, config: config, context: context)
        return inspection
    }

    // MARK: - Evidence

    static let visionTokens: Set<String> = [
        "vision_tower", "visual", "vision_model", "vision_encoder", "embed_vision", "vision_embed_tokens", "vit",
    ]

    static func hasVisionTensor(_ names: [String]) -> Bool {
        names.contains { name in
            name.split(separator: ".").prefix(3).contains { visionTokens.contains(String($0)) }
        }
    }

    private static func nonEmptyObject(_ value: Any?) -> Bool {
        guard let dict = value as? [String: Any] else { return false }
        return !dict.isEmpty
    }

    private static func categoryInputs(
        root: String, names: Set<String>, presentNames: Set<String>, config: [String: Any],
        tensorNames: [String], context: ModelInspectionContext
    ) -> ModelCategoryInputs {
        var inputs = ModelCategoryInputs(name: context.name)
        inputs.architectures = (config["architectures"] as? [String]) ?? []
        inputs.modelType = config["model_type"] as? String
        inputs.textModelType = (config["text_config"] as? [String: Any])?["model_type"] as? String
        inputs.hasVisionConfig = nonEmptyObject(config["vision_config"]) || nonEmptyObject(config["vit_config"])
            || (config["mm_vision_tower"] as? String).map { !$0.isEmpty } == true
        inputs.hasAudioConfig = nonEmptyObject(config["audio_config"])
        inputs.visionWeights = presentNames.contains("optiq_vision.safetensors") || hasVisionTensor(tensorNames)
        inputs.isOptiQ = names.contains("optiq_metadata.json")

        if let data = FileManager.default.contents(atPath: RegistryFiles.join(root, "modules.json")),
           let modules = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
            inputs.stModuleTypes = modules.compactMap { $0["type"] as? String }
        }
        if names.contains("config_sentence_transformers.json") {
            inputs.hasSTConfig = true
            inputs.stConfigModelType = RegistryFiles.readJSONObject(
                RegistryFiles.join(root, "config_sentence_transformers.json")
            )?["model_type"] as? String
        }
        if names.contains("README.md") {
            let front = readmeFrontMatter(RegistryFiles.join(root, "README.md"))
            inputs.readmeBaseModels = front.baseModels
            inputs.readmePipelineTag = front.pipelineTag
            inputs.readmeTags = front.tags
        }
        return inputs
    }

    /// The few README front-matter fields that hint at a category. A line
    /// reader, not a YAML parser: `key: value` and `key:` followed by
    /// `- item` lines.
    static func readmeFrontMatter(_ path: String) -> (baseModels: [String], pipelineTag: String?, tags: [String]) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return ([], nil, []) }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16 * 1024),
              let text = String(data: data, encoding: .utf8)
        else { return ([], nil, []) }
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return ([], nil, []) }

        var base: [String] = [], tags: [String] = [], pipeline: String?
        var current: String?
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            if trimmed.hasPrefix("- "), let key = current {
                let item = String(trimmed.dropFirst(2)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                if key == "base_model" { base.append(item) }
                if key == "tags" { tags.append(item) }
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":"), !line.hasPrefix(" ") else { continue }
            let key = String(trimmed[..<colon])
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            current = key
            if !value.isEmpty {
                if key == "base_model" { base.append(value) }
                if key == "pipeline_tag" { pipeline = value }
                if key == "tags" { tags.append(value) }
            }
        }
        return (base, pipeline, tags)
    }

    // MARK: - Code (R3)

    /// Every config file a Hugging Face loader may read an `auto_map` from.
    /// Any top-level `.json` declaring one counts too, so a loader added later
    /// can't slip past.
    static let autoMapFiles = [
        "config.json", "tokenizer_config.json", "processor_config.json",
        "preprocessor_config.json", "image_processor_config.json",
        "feature_extractor_config.json", "generation_config.json",
    ]

    /// Fails closed: a folder too large or deep to check completely is
    /// treated as containing code. The fingerprint hashes every `.py` file's
    /// contents (hidden ones included), so an allowance lapses on any edit.
    private static func codeFinding(
        root: String, files: [RegistryWalkedFile], walkHitLimit: Bool, config: [String: Any]?
    ) -> ModelCodeFinding? {
        var autoMapIn: [String] = []
        var hasher = SHA256()
        let topLevelJSON = files
            .filter { !$0.relativePath.contains("/") && $0.relativePath.hasSuffix(".json") }
            .map(\.relativePath)
        let candidates = autoMapFiles + topLevelJSON.filter { !autoMapFiles.contains($0) }.sorted()
        for name in candidates {
            let object: [String: Any]? = name == "config.json"
                ? config
                : RegistryFiles.readJSONObject(RegistryFiles.join(root, name))
            guard let autoMap = object?["auto_map"] else { continue }
            autoMapIn.append(name)
            hasher.update(data: Data(name.utf8))
            hasher.update(data: (try? JSONSerialization.data(withJSONObject: autoMap, options: [.sortedKeys, .fragmentsAllowed])) ?? Data())
        }
        let py = files.filter { $0.relativePath.hasSuffix(".py") }.sorted { $0.relativePath < $1.relativePath }
        for f in py {
            hasher.update(data: Data("\(f.relativePath)\n".utf8))
            if let real = f.realPath, let data = FileManager.default.contents(atPath: real) {
                hasher.update(data: data)
            } else {
                hasher.update(data: Data("unreadable".utf8))
            }
        }
        if walkHitLimit {
            hasher.update(data: Data("walk-limit".utf8))
            autoMapIn.append("(folder too large to check every file)")
        }
        guard !autoMapIn.isEmpty || !py.isEmpty else { return nil }
        return ModelCodeFinding(
            autoMapIn: autoMapIn,
            pythonFiles: py.map(\.relativePath),
            fingerprint: hasher.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    // MARK: - Launch facts

    private static func facts(
        root: String, own: [RegistryWalkedFile], names: Set<String>, config: [String: Any], context: ModelInspectionContext
    ) -> DiscoveredModel {
        func has(_ file: String) -> Bool { names.contains(file) || names.contains("optiq/" + file) }
        // Sidecars are weights too, but they aren't the base model; count the
        // base shards so the size reads like the model's own.
        let shards = own.filter { $0.relativePath.hasSuffix(".safetensors") && !$0.relativePath.contains("/") }
        let base = shards.filter { $0.name != "mtp.safetensors" && $0.name != "optiq_vision.safetensors" }
        let weightsBytes = (base.isEmpty ? shards : base).reduce(Int64(0)) { $0 + $1.size }
        let textConfig = (config["text_config"] as? [String: Any]) ?? config
        let modelType = config["model_type"] as? String
        let rootURL = URL(fileURLWithPath: root, isDirectory: true)

        return DiscoveredModel(
            id: context.clientID,
            publisher: context.publisher,
            name: context.name,
            path: rootURL,
            weightsBytes: weightsBytes,
            hasMTP: has("mtp.safetensors"),
            kvPlan: names.contains("kv_config.json")
                ? ModelDiscovery.readKVPlan(rootURL.appendingPathComponent("kv_config.json"))
                : nil,
            moe: ModelDiscovery.readMoE(textConfig),
            hasVision: has("optiq_vision.safetensors"),
            audio: AudioCapability.detect(
                // A key present but explicitly null (the 26B) is not a
                // declaration; `as? [String: Any]` rejects NSNull.
                audioConfigPresent: config["audio_config"] is [String: Any],
                modelType: modelType
            ),
            template: ModelDiscovery.readTemplateFeatures(rootURL.appendingPathComponent("chat_template.jinja")),
            isOptiQ: names.contains("optiq_metadata.json"),
            quant: ModelDiscovery.readQuantProfile(
                config: config,
                metadataURL: rootURL.appendingPathComponent("optiq_metadata.json"),
                hasMetadata: names.contains("optiq_metadata.json")
            ),
            attention: ModelDiscovery.readAttention(textConfig),
            modelType: modelType,
            nativeContext: textConfig["max_position_embeddings"] as? Int
        )
    }
}

// MARK: - Receipt

/// `mlx-bar.json`, the receipt mlx-bar writes into a model folder it
/// creates (research §14.3, plan §1). M4's downloader writes it with status
/// "downloading" and marks it "complete" once every file verifies; "Copy into
/// mlx-bar" writes a complete one. Read leniently: unknown keys are ignored.
public struct ModelReceipt: Codable, Hashable, Sendable {
    public static let downloading = "downloading"
    public static let complete = "complete"

    public struct File: Codable, Hashable, Sendable {
        public let path: String
        public let size: Int64
        public let sha256: String?
        /// The Hub's git blob id, written by downloads (M4): the only
        /// checksum the Hub gives for small files. Absent in older receipts.
        public let gitOID: String?

        public init(path: String, size: Int64, sha256: String?, gitOID: String? = nil) {
            self.path = path
            self.size = size
            self.sha256 = sha256
            self.gitOID = gitOID
        }
    }

    public var status: String
    public var repo: String?
    public var revision: String?
    /// Set when the folder was copied in from a connected source.
    public var copiedFrom: String?
    public var files: [File]?

    public init(status: String, repo: String?, revision: String? = nil, copiedFrom: String? = nil, files: [File]? = nil) {
        self.status = status
        self.repo = repo
        self.revision = revision
        self.copiedFrom = copiedFrom
        self.files = files
    }

    static func read(_ path: String) -> ModelReceipt? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(ModelReceipt.self, from: data)
    }
}
