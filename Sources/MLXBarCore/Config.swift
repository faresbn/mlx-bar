// SPDX-License-Identifier: Apache-2.0
//
// AppConfig: mlx-bar's settings, `config.json` in the data folder.
//
// The file is mlx-bar's alone; no engine reads it. Engines get what they need
// as flags and environment variables at launch.
//
// Removed from OptiQ Bar's config (plan §2): the optiq path (mlx-bar installs
// its own), the bind address and LAN fields (mlx-bar binds this Mac only), the
// single models folder (now a list of sources), keep-serving-on-quit (engines
// always stop with mlx-bar), and the client API-key settings (each engine gets
// a per-launch key instead, see EngineKey).

import Foundation
import os

// MARK: - Per-model overrides

/// Layered on top of `LaunchPlan`'s auto-derived flags. Every field is
/// optional and `nil` means "let auto-derivation decide". That distinction
/// matters for `mtp`/`kvConfig`, where `false` is a real choice to suppress a
/// flag the model folder would otherwise earn.
public struct ModelOverride: Codable, Equatable, Sendable {
    /// nil = auto (on when `mtp.safetensors` is present).
    public var mtp: Bool?
    /// nil = auto (on when `kv_config.json` is present in the model folder).
    public var kvConfig: Bool?
    /// Only meaningful when MTP is on. nil = optiq's default (2).
    public var mtpDepth: Int?
    /// "auto" (default), "off", or an integer token cap.
    public var maxContext: String?
    /// Seconds of idleness before optiq unloads the model. nil or 0 = stay
    /// resident. (mlx-bar's own idle timer replaces this in M3.)
    public var idleTimeout: Int?
    /// Cap on requests decoding in parallel. nil = optiq's default.
    public var maxConcurrent: Int?
    /// Scale reported usage token counts. nil = 1.0 (off).
    public var contextScale: Double?
    /// MoE expert streaming: "auto" (or nil), "always" or "never".
    public var streamExperts: String?
    /// Escape hatch appended verbatim, after everything derived above.
    public var extraArgs: [String]?

    public init(
        mtp: Bool? = nil, kvConfig: Bool? = nil, mtpDepth: Int? = nil,
        maxContext: String? = nil, idleTimeout: Int? = nil, maxConcurrent: Int? = nil,
        contextScale: Double? = nil, streamExperts: String? = nil, extraArgs: [String]? = nil
    ) {
        self.mtp = mtp
        self.kvConfig = kvConfig
        self.mtpDepth = mtpDepth
        self.maxContext = maxContext
        self.idleTimeout = idleTimeout
        self.maxConcurrent = maxConcurrent
        self.contextScale = contextScale
        self.streamExperts = streamExperts
        self.extraArgs = extraArgs
    }

    public static let empty = ModelOverride()

    public var isEmpty: Bool { self == .empty }
}

// MARK: - Model sources

/// A folder mlx-bar reads models from, besides its own `models/` folder,
/// which is always present and isn't listed here. Nothing is connected until
/// the user accepts it (M2).
public struct ModelSource: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case lmStudio
        case omlx
        case huggingFaceCache
        case folder
    }

    public var path: String
    public var kind: Kind

    public init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }

    public var url: URL { URL(fileURLWithPath: AppPaths.expandTilde(path), isDirectory: true) }
}

// MARK: - App config

public struct AppConfig: Codable, Equatable, Sendable {
    /// The front door's port, on 127.0.0.1 and [::1]. A setting for when
    /// something else holds 8000.
    public var port: Int
    /// Folders the user connected. mlx-bar's own `models/` is implicit.
    public var modelSources: [ModelSource]
    /// Minutes of no requests before a model is unloaded.
    public var idleUnloadMinutes: Int
    /// The "Don't ask again" switch, inverted: true means ask before a load
    /// that doesn't fit.
    public var askBeforeLoading: Bool
    /// Memory kept back for the rest of the Mac, in decimal GB.
    public var memoryReserveGB: Double
    /// Models to load when mlx-bar opens, through the gate (plan §12, S3).
    /// Off for every model by default.
    public var loadAtLaunch: [String]
    /// How you chose to start on the first-launch window: "baseline",
    /// "apple" or "existing". nil until you've answered, which is what shows
    /// the window.
    public var startChoice: String?
    public var modelOverrides: [String: ModelOverride]
    /// Web origins allowed through the front door (plan §11, R1). Empty: no
    /// web page gets in.
    public var allowedOrigins: [String]
    /// Which figure check 2 uses for what the Mac can spare (plan §5, O5),
    /// set from M3's measurement.
    public var spareFigure: SpareFigure
    /// List embedding models in /v1/models (plan §12, O8). Off: AnythingLLM's
    /// chat dropdown would offer them for chat.
    public var listEmbeddingModels: Bool = false

    // MARK: Defaults

    public static let `default` = AppConfig(
        port: 8000,
        modelSources: [],
        idleUnloadMinutes: 30,
        askBeforeLoading: true,
        memoryReserveGB: 3,
        loadAtLaunch: [],
        startChoice: nil,
        modelOverrides: [:],
        allowedOrigins: [],
        spareFigure: .kernelAvailable
    )

    public init(
        port: Int,
        modelSources: [ModelSource],
        idleUnloadMinutes: Int,
        askBeforeLoading: Bool,
        memoryReserveGB: Double,
        loadAtLaunch: [String],
        startChoice: String?,
        modelOverrides: [String: ModelOverride],
        allowedOrigins: [String] = [],
        spareFigure: SpareFigure = .kernelAvailable
    ) {
        self.port = port
        self.modelSources = modelSources
        self.idleUnloadMinutes = idleUnloadMinutes
        self.askBeforeLoading = askBeforeLoading
        self.memoryReserveGB = memoryReserveGB
        self.loadAtLaunch = loadAtLaunch
        self.startChoice = startChoice
        self.modelOverrides = modelOverrides
        self.allowedOrigins = allowedOrigins
        self.spareFigure = spareFigure
    }

    // Tolerate a hand-edited file missing any key. Unknown keys (including
    // OptiQ Bar's old ones, should someone copy a file across) are ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.default
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? d.port
        modelSources = try c.decodeIfPresent([ModelSource].self, forKey: .modelSources) ?? d.modelSources
        idleUnloadMinutes = try c.decodeIfPresent(Int.self, forKey: .idleUnloadMinutes) ?? d.idleUnloadMinutes
        askBeforeLoading = try c.decodeIfPresent(Bool.self, forKey: .askBeforeLoading) ?? d.askBeforeLoading
        memoryReserveGB = try c.decodeIfPresent(Double.self, forKey: .memoryReserveGB) ?? d.memoryReserveGB
        loadAtLaunch = try c.decodeIfPresent([String].self, forKey: .loadAtLaunch) ?? d.loadAtLaunch
        startChoice = try c.decodeIfPresent(String.self, forKey: .startChoice)
        modelOverrides = try c.decodeIfPresent([String: ModelOverride].self, forKey: .modelOverrides) ?? [:]
        allowedOrigins = try c.decodeIfPresent([String].self, forKey: .allowedOrigins) ?? d.allowedOrigins
        spareFigure = (try? c.decodeIfPresent(SpareFigure.self, forKey: .spareFigure)) ?? d.spareFigure
        listEmbeddingModels = try c.decodeIfPresent(Bool.self, forKey: .listEmbeddingModels) ?? false
    }

    /// The front door binds this Mac only.
    public static let host = "127.0.0.1"

    /// What to paste into an OpenAI-compatible client.
    public var openAIBaseURL: String { "http://\(AppConfig.host):\(port)/v1" }
    /// The address AnythingLLM's oMLX connection takes.
    public var baseURL: String { "http://\(AppConfig.host):\(port)" }

    public func override(for modelID: String) -> ModelOverride {
        modelOverrides[modelID] ?? .empty
    }
}

// MARK: - Store

/// Loads and saves `config.json`. Writes are atomic, so a crash mid-save
/// can't leave a truncated file.
public enum AppConfigStore {
    private static let log = Logger(subsystem: "io.github.faresbn.mlx-bar", category: "config")

    public static var url: URL { AppPaths.configURL }

    /// True before the first save. The app reads it to decide whether this is
    /// a genuinely first launch.
    public static var hasStoredConfig: Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Loads the config. A file that exists but can't be read is set aside
    /// with a timestamp, never deleted, and defaults are used (plan §11, R20).
    public static func load(from url: URL = AppConfigStore.url) -> AppConfig {
        guard let data = try? Data(contentsOf: url) else { return .default }
        do {
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            let aside = setAside(url)
            log.error("config.json unreadable (\(String(describing: error), privacy: .public)); set aside as \(aside?.lastPathComponent ?? "nothing", privacy: .public), using defaults")
            return .default
        }
    }

    public static func save(_ config: AppConfig, to url: URL = AppConfigStore.url) {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(config).write(to: url, options: .atomic)
            // An atomic write creates a fresh file with the default mode, so
            // owner-only has to be reapplied after every save (plan §11, R2).
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            log.error("failed to save config.json: \(String(describing: error), privacy: .public)")
        }
    }
}

/// Moves an unreadable file aside as `<name>.corrupt-<timestamp>.<ext>`, in
/// the same folder. Returns the new location, or nil if the move failed (the
/// file is then left exactly where it was).
@discardableResult
public func setAside(_ url: URL, now: Date = Date()) -> URL? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let stamp = formatter.string(from: now)
    let ext = url.pathExtension
    let stem = url.deletingPathExtension().lastPathComponent
    let name = ext.isEmpty ? "\(stem).corrupt-\(stamp)" : "\(stem).corrupt-\(stamp).\(ext)"
    let target = url.deletingLastPathComponent().appendingPathComponent(name)
    do {
        try FileManager.default.moveItem(at: url, to: target)
        return target
    } catch {
        return nil
    }
}
