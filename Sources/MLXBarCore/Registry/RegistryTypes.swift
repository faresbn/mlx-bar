// SPDX-License-Identifier: Apache-2.0
//
// What the registry tells the rest of mlx-bar: every value here is Sendable
// and immutable, so the Settings → Models pane, the menu, the gate (M3) and
// oMLX's setup (M5) can all read the same snapshot from any thread.
//
// The snapshot comes from `ModelRegistry` (an actor). Read it with
// `await registry.snapshot`, or follow `await registry.updates()`.

import Foundation

// MARK: - Identity

/// A model's identity: the exact resolved path of the folder an engine loads
/// (for a Hugging Face cache entry, its snapshot folder). Compared exactly,
/// never by substring (bug 6), so `…-4bit` and `…-4bit-DWQ` are two models.
public struct ModelKey: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let path: String

    public init(path: String) { self.path = path }

    public var description: String { path }
    public static func < (a: ModelKey, b: ModelKey) -> Bool { a.path < b.path }
}

/// A source's identity: its folder path, tilde-expanded and standardised.
public struct SourceID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let path: String

    public init(path: String) {
        self.path = (AppPaths.expandTilde(path) as NSString).standardizingPath
    }

    public var description: String { path }
}

// MARK: - Sources

public enum SourceKind: String, Codable, Sendable, CaseIterable {
    /// mlx-bar's own `models/` folder: always present, never offered.
    case mlxBar
    case lmStudio
    case omlx
    case huggingFaceCache
    case folder

    public init(_ kind: ModelSource.Kind) {
        switch kind {
        case .lmStudio: self = .lmStudio
        case .omlx: self = .omlx
        case .huggingFaceCache: self = .huggingFaceCache
        case .folder: self = .folder
        }
    }

    /// The config's kind, for a source the user connects. nil for mlx-bar's
    /// own folder, which isn't stored in config.
    public var configKind: ModelSource.Kind? {
        switch self {
        case .mlxBar: return nil
        case .lmStudio: return .lmStudio
        case .omlx: return .omlx
        case .huggingFaceCache: return .huggingFaceCache
        case .folder: return .folder
        }
    }

    public var displayName: String {
        switch self {
        case .mlxBar: return "mlx-bar"
        case .lmStudio: return "LM Studio"
        case .omlx: return "oMLX"
        case .huggingFaceCache: return "Hugging Face cache"
        case .folder: return "Folder"
        }
    }
}

public enum SourceStatus: Hashable, Codable, Sendable {
    /// Not scanned yet this launch, and nothing saved from before.
    case unknown
    case available
    /// The folder isn't there (renamed, or a drive unplugged). Its models stay
    /// listed as unavailable, and come back by themselves when it returns
    /// (plan §12, S4).
    case missing
    /// There, but not a readable folder.
    case unreadable(String)
}

public struct SourceState: Hashable, Sendable, Identifiable {
    public let id: SourceID
    public let kind: SourceKind
    public let status: SourceStatus
    public let isScanning: Bool
    public let lastScanned: Date?
    /// Models that can be loaded or are on their way (ready or incomplete).
    public let modelCount: Int
    /// Entries flagged Empty, Broken or Not sure.
    public let flaggedCount: Int

    public var path: String { id.path }
    public var displayPath: String { AppPaths.abbreviateTilde(id.path) }
}

/// A source mlx-bar could connect: it exists and holds at least one model.
/// Nothing is connected until the user accepts (plan §4).
public struct SourceSuggestion: Hashable, Sendable, Identifiable {
    public let kind: SourceKind
    public let path: String
    /// Ready, incomplete or broken models found there.
    public let modelCount: Int

    public var id: String { path }
    public var displayPath: String { AppPaths.abbreviateTilde(path) }

    /// What to append to `AppConfig.modelSources` when the user accepts.
    public var modelSource: ModelSource {
        ModelSource(path: AppPaths.abbreviateTilde(path), kind: kind.configKind ?? .folder)
    }
}

// MARK: - Health

/// Whether a folder is a usable model. Anything but `.ready` is flagged, not
/// hidden, and never loaded.
public enum ModelHealth: Hashable, Codable, Sendable {
    case ready
    /// A folder with no files.
    case empty
    /// Weights listed but missing, a cut-off file, links to data that's gone,
    /// or a Hugging Face cache entry whose data has no names.
    case broken(String)
    /// Something mlx-bar can't read: an unknown format, a config with no
    /// weights, weights with no config. Says what it found.
    case notSure(String)
    /// Still being written by another app or a download (plan §11, R24).
    /// Rescanned when the folder changes; never loaded until complete.
    case incomplete(String)

    public var isReady: Bool { self == .ready }
    public var isIncomplete: Bool { if case .incomplete = self { return true } else { return false } }
    public var isFlagged: Bool {
        switch self {
        case .empty, .broken, .notSure: return true
        case .ready, .incomplete: return false
        }
    }

    /// "Empty", "Broken", "Not sure", "Incomplete", or "Ready".
    public var label: String {
        switch self {
        case .ready: return "Ready"
        case .empty: return "Empty"
        case .broken: return "Broken"
        case .notSure: return "Not sure"
        case .incomplete: return "Incomplete"
        }
    }

    /// What was found, for the info sheet.
    public var explanation: String {
        switch self {
        case .ready: return "Complete and readable."
        case .empty: return "A folder with no files."
        case .broken(let why), .notSure(let why), .incomplete(let why): return why
        }
    }
}

// MARK: - Category

public enum ModelCategory: String, Codable, Sendable, CaseIterable {
    case chat
    case embedding
    case reranker
    case speechToText
    case textToSpeech
    /// A speculative-decoding drafter (Gemma's `-assistant` repos). Used only
    /// with its target; never listed as a model to chat with.
    case drafter
    case unknown

    public var displayName: String {
        switch self {
        case .chat: return "Chat"
        case .embedding: return "Embeddings"
        case .reranker: return "Reranker"
        case .speechToText: return "Speech to text"
        case .textToSpeech: return "Text to speech"
        case .drafter: return "Drafter"
        case .unknown: return "Unknown"
        }
    }

    /// Runs on oMLX only (embeddings, rerankers, speech).
    public var needsOMLX: Bool {
        switch self {
        case .embedding, .reranker, .speechToText, .textToSpeech: return true
        case .chat, .drafter, .unknown: return false
        }
    }
}

public enum ModelCategoryConfidence: String, Codable, Sendable {
    /// A file in the folder says so.
    case confident
    /// Inferred from a name or a weak hint; shown as a guess you can correct.
    case guess
    /// You corrected it.
    case corrected
}

/// How a model's category was decided, so the UI can say why.
public struct ModelClassification: Hashable, Codable, Sendable {
    public let category: ModelCategory
    public let confidence: ModelCategoryConfidence
    /// Plain-language reason, e.g. "sentence-transformers files (modules.json)".
    public let reason: String
    /// Vision only when both a vision config and vision weights are present.
    public let vision: Bool
    /// The config declares an audio encoder. A flag, not a category.
    public let audioInput: Bool

    public init(category: ModelCategory, confidence: ModelCategoryConfidence, reason: String, vision: Bool, audioInput: Bool) {
        self.category = category
        self.confidence = confidence
        self.reason = reason
        self.vision = vision
        self.audioInput = audioInput
    }
}

// MARK: - Code (plan §11, R3)

/// The folder carries code that could run when the model loads: an
/// `auto_map` (optiq turns on "trust remote code" for it) or `.py` files.
/// Such a model is blocked until allowed, one model at a time.
public struct ModelCodeFinding: Hashable, Codable, Sendable {
    /// Which files declare `auto_map` (config.json, tokenizer_config.json).
    public let autoMapIn: [String]
    /// `.py` files, relative to the model folder.
    public let pythonFiles: [String]
    /// Changes when the code changes, so an allowance lapses if it does.
    public let fingerprint: String

    public var summary: String {
        var parts: [String] = []
        if !autoMapIn.isEmpty { parts.append("auto_map in \(autoMapIn.joined(separator: ", "))") }
        if !pythonFiles.isEmpty {
            let shown = pythonFiles.prefix(3).joined(separator: ", ")
            parts.append(pythonFiles.count > 3 ? "\(shown) and \(pythonFiles.count - 3) more" : shown)
        }
        return "Contains code: " + parts.joined(separator: "; ")
    }
}

// MARK: - Engines

/// Which engines can run a model, and which one runs it by default.
public struct ModelEngineBinding: Hashable, Sendable {
    /// Engines that can run this model, best first, whether or not they run
    /// yet on this Mac.
    public let capable: [EngineID]
    /// The subset that can serve now.
    public let available: [EngineID]
    /// The best available engine; nil when none can run it yet.
    public let defaultEngine: EngineID?
    /// Why there's no default, e.g. "needs oMLX (M5)".
    public let note: String?
}

// MARK: - Models

public enum ModelFolderLayout: String, Codable, Sendable {
    /// `publisher/model`, as LM Studio and oMLX's two-level folders keep them.
    case publisherModel
    /// mlx-bar's own `publisher--model`.
    case mlxBar
    /// A single folder with no publisher above it.
    case flat
    /// `models--publisher--model`, with snapshots linking into blobs.
    case huggingFaceCache
}

/// One place a model lives.
public struct ModelLocation: Hashable, Codable, Sendable {
    public let sourceID: SourceID
    public let sourceKind: SourceKind
    /// The folder you'd see and remove: the model folder, or for a Hugging
    /// Face cache entry its `models--…` folder.
    public let path: String
    /// The folder an engine loads (the snapshot, for a cache entry).
    public let modelRoot: String
    public let layout: ModelFolderLayout

    public var displayPath: String { AppPaths.abbreviateTilde(path) }
}

public struct ModelCopyHint: Hashable, Sendable {
    public let key: ModelKey
    public let clientID: String
}

public struct RegistryModel: Hashable, Sendable, Identifiable {
    public let key: ModelKey
    /// `publisher/model`: what clients send as `model`.
    public let clientID: String
    public let publisher: String?
    public let name: String
    /// Where it lives, primary first (mlx-bar's own folder, then the sources
    /// in config order). Two when the same files are reached by two paths.
    public let locations: [ModelLocation]
    public let health: ModelHealth
    public let classification: ModelClassification
    /// What the folder said, before any correction.
    public let detectedClassification: ModelClassification
    /// Sum of the real files' sizes (links followed), in bytes.
    public let sizeBytes: Int64
    public let code: ModelCodeFinding?
    /// You allowed this model's code (R3).
    public let codeAllowed: Bool
    public let binding: ModelEngineBinding
    /// A separate copy with the same config and weight sizes as another
    /// model. Kept as its own entry: different fine-tunes can match on both.
    public let looksLikeCopyOf: ModelCopyHint?
    /// Other models whose client id matches this one only when case is
    /// ignored, e.g. `Qwen/X` and `qwen/x` (R22). Flagged, not blocked:
    /// clients still reach each by its exact id.
    public let idConflicts: [ModelKey]
    /// An earlier model (mlx-bar's own folder first, then sources in config
    /// order) has exactly this client id, so clients reach that one, not this.
    public let shadowedBy: ModelCopyHint?
    /// False when every location's source is missing (S4).
    public let isAvailable: Bool
    /// The facts `LaunchPlan` needs. nil unless the folder is ready.
    public let facts: DiscoveredModel?

    public var id: ModelKey { key }
    public var category: ModelCategory { classification.category }
    public var primaryLocation: ModelLocation { locations[0] }
    public var displayPath: String { primaryLocation.displayPath }
    public var sizeLabel: String { RegistrySizes.label(sizeBytes) }

    /// Why this model can't load right now; empty when it can.
    public var loadBlockers: [String] {
        var out: [String] = []
        if !isAvailable { out.append("Its folder is missing.") }
        if !health.isReady { out.append("\(health.label): \(health.explanation)") }
        if category == .drafter { out.append("A drafter runs only alongside its target model.") }
        if let code, !codeAllowed { out.append(code.summary + ". Allow it for this model first.") }
        if health.isReady, category != .drafter, binding.defaultEngine == nil, let note = binding.note { out.append(note.prefix(1).uppercased() + note.dropFirst() + ".") }
        return out
    }

    public var canLoad: Bool { loadBlockers.isEmpty }
}

/// The empty state the Models pane and menu show.
public enum RegistryEmptyState: Hashable, Sendable {
    /// No sources connected besides mlx-bar's own folder, which has no models.
    case noSourcesConnected
    /// Sources are connected, but none holds a usable model.
    case noUsableModels
}

public struct RegistrySnapshot: Hashable, Sendable {
    /// mlx-bar's own folder first, then connected sources in config order.
    public let sources: [SourceState]
    /// Every entry: ready, incomplete and flagged. Sorted by client id.
    public let models: [RegistryModel]
    public let isScanning: Bool
    public let generatedAt: Date

    public static let initial = RegistrySnapshot(sources: [], models: [], isScanning: false, generatedAt: .distantPast)

    /// Models a client can be offered: loadable, and not shadowed by an
    /// earlier model with the same id.
    public var listable: [RegistryModel] {
        models.filter { $0.canLoad && $0.shadowedBy == nil }
    }

    public var flagged: [RegistryModel] { models.filter { $0.health.isFlagged } }
    public var emptyFolders: [RegistryModel] { models.filter { $0.health == .empty } }
    /// Offer "Remove all empty folders" when this is true.
    public var offersRemoveAllEmptyFolders: Bool { !emptyFolders.isEmpty }

    public var emptyState: RegistryEmptyState? {
        guard listable.isEmpty else { return nil }
        return sources.contains(where: { $0.kind != .mlxBar }) ? .noUsableModels : .noSourcesConnected
    }

    public func model(_ key: ModelKey) -> RegistryModel? { models.first { $0.key == key } }

    /// The model a client's `model` field names: an exact match first, then
    /// a unique case-insensitive one. nil when absent or ambiguous.
    public func model(forClientID id: String) -> RegistryModel? {
        let candidates = listable
        let exact = candidates.filter { $0.clientID == id }
        if exact.count == 1 { return exact[0] }
        if exact.count > 1 { return nil }
        let folded = candidates.filter { $0.clientID.lowercased() == id.lowercased() }
        return folded.count == 1 ? folded[0] : nil
    }
}

// MARK: - Actions

public struct ModelTrashOutcome: Hashable, Sendable {
    public let path: String
    /// Where it went in the Trash, when macOS says.
    public let trashedTo: String?
}

public enum ModelTrashRefusal: Error, Hashable, Sendable, CustomStringConvertible {
    case unknownModel
    case unknownLocation(String)
    case missing(String)
    case isLink(String)
    case outsideConnectedSources(String)
    case isSourceRoot(String)
    case changedSinceScan(String)
    case failed(String)

    public var description: String {
        switch self {
        case .unknownModel: return "That model isn't in the registry any more."
        case .unknownLocation(let p): return "\(p) isn't one of this model's locations."
        case .missing(let p): return "\(p) isn't there any more."
        case .isLink(let p): return "\(p) is a link; mlx-bar never follows a link to remove what it points at."
        case .outsideConnectedSources(let p): return "\(p) isn't inside a connected source."
        case .isSourceRoot(let p): return "\(p) is a source folder itself, not a model in it."
        case .changedSinceScan(let p): return "\(p) changed since it was scanned. Look again before removing it."
        case .failed(let why): return "Couldn't move it to the Trash: \(why)"
        }
    }
}

public struct RegistryEmptyFolderCleanup: Hashable, Sendable {
    public let trashed: [ModelTrashOutcome]
    /// Paths left alone, with why (they gained files, or a check failed).
    public let skipped: [String: String]
}

public struct ModelCopyProgress: Hashable, Sendable {
    public enum Phase: String, Sendable {
        case checkingSpace, copying, verifying, registering, done
    }
    public let phase: Phase
    public let bytesDone: Int64
    public let bytesTotal: Int64
    public let currentFile: String?

    public var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0 }
}

public enum ModelCopyFailure: Error, Hashable, Sendable, CustomStringConvertible {
    case unknownModel
    case notReady(String)
    case alreadyInMLXBar
    case destinationExists(String)
    case notEnoughSpace(needed: Int64, available: Int64)
    case verificationFailed(String)
    case cancelled
    case failed(String)

    public var description: String {
        switch self {
        case .unknownModel: return "That model isn't in the registry any more."
        case .notReady(let why): return "Only a complete model can be copied (\(why))."
        case .alreadyInMLXBar: return "It's already in mlx-bar's folder."
        case .destinationExists(let p): return "\(p) already exists in mlx-bar's folder."
        case .notEnoughSpace(let needed, let available):
            return "Not enough space: needs \(RegistrySizes.label(needed)), \(RegistrySizes.label(available)) free."
        case .verificationFailed(let f): return "The copy of \(f) doesn't match the original; nothing was kept."
        case .cancelled: return "Copy cancelled; nothing was kept."
        case .failed(let why): return "Copy failed: \(why). Nothing was kept."
        }
    }
}

// MARK: - Sizes

public enum RegistrySizes {
    /// Decimal GB/MB, labelled (plan §11, R23).
    public static func label(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 { return String(format: "%.1f GB", Double(bytes) / 1_000_000_000) }
        if bytes >= 1_000_000 { return String(format: "%.0f MB", Double(bytes) / 1_000_000) }
        if bytes >= 1_000 { return String(format: "%.0f KB", Double(bytes) / 1_000) }
        return "\(bytes) bytes"
    }
}
