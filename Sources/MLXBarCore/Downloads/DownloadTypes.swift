// SPDX-License-Identifier: Apache-2.0
//
// What the downloader takes, reports and fails with. Everything here is
// Sendable, so the first-launch window and Settings (Swift 5, main thread)
// read snapshots and never touch the actor's state.

import Foundation

/// One repo at one revision.
public struct DownloadRequest: Sendable, Hashable {
    /// `publisher/model`.
    public var repo: String
    /// A commit, pinned. A branch name is resolved to its commit at the check,
    /// and the receipt records the commit.
    public var revision: String
    /// What the caller expects, for display before the check (the baseline
    /// table's figure). The check's own total is what counts.
    public var expectedBytes: Int64?

    public init(repo: String, revision: String, expectedBytes: Int64? = nil) {
        self.repo = repo
        self.revision = revision
        self.expectedBytes = expectedBytes
    }
}

/// One file of a repo at a revision, as the Hub lists it.
public struct HubFile: Sendable, Hashable, Codable {
    public var path: String
    public var size: Int64
    /// SHA-256 of the content, for files stored in LFS or Xet.
    public var sha256: String?
    /// The git blob id (SHA-1 of "blob <size>\0" + content), which the Hub
    /// gives for every file. The only checksum small files have.
    public var gitOID: String?

    public init(path: String, size: Int64, sha256: String?, gitOID: String?) {
        self.path = path
        self.size = size
        self.sha256 = sha256
        self.gitOID = gitOID
    }
}

/// Something the first-launch window or Settings shows before a download
/// starts, and that the person has to accept for it to start.
public enum DownloadWarning: Sendable, Hashable, CustomStringConvertible {
    /// R3: the repo carries code (`.py` files, or an `auto_map` that makes
    /// optiq turn on "trust remote code"). The registry still blocks loading
    /// it until it's allowed.
    case containsCode(pythonFiles: [String], autoMapIn: [String])
    /// It can't fit mlx-bar's memory budget even alone at the smallest useful
    /// context, so it would be "Too big for this Mac".
    case tooBigForThisMac(needed: Int64, budget: Int64)

    public enum Kind: Sendable, Hashable { case containsCode, tooBigForThisMac }

    public var kind: Kind {
        switch self {
        case .containsCode: .containsCode
        case .tooBigForThisMac: .tooBigForThisMac
        }
    }

    public var description: String {
        switch self {
        case .containsCode(let py, let autoMap):
            var parts: [String] = []
            if !autoMap.isEmpty { parts.append("auto_map in \(autoMap.joined(separator: ", "))") }
            if !py.isEmpty { parts.append("\(py.count) Python file\(py.count == 1 ? "" : "s") (\(py.prefix(3).joined(separator: ", ")))") }
            return "This model contains code: \(parts.joined(separator: "; ")). Code in a model can run on your Mac when it loads, so mlx-bar won't load it until you allow it."
        case .tooBigForThisMac(let needed, let budget):
            return "Too big for this Mac: it needs \(MemoryUnits.label(needed)) at the smallest useful context, and mlx-bar's budget is \(MemoryUnits.label(budget))."
        }
    }
}

public enum DownloadError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidRepo(String)
    case invalidRevision(String)
    /// The Hub's reason, when it gave one.
    case gated(repo: String, reason: String?)
    case repoNotFound(repo: String, reason: String?)
    case revisionNotFound(repo: String, revision: String, reason: String?)
    case rateLimited(reason: String?)
    case hub(status: Int, reason: String?)
    case network(String)
    case badListing(String)
    /// R4: a listed file name that isn't a plain relative path inside the
    /// folder.
    case unsafeFileName(String)
    /// R22: another folder with the same name, ignoring case.
    case nameCollision(existing: String)
    case alreadyDownloaded(String)
    case alreadyRunning(String)
    /// R18: the size plus 10%, less what's already on disk.
    case notEnoughSpace(needed: Int64, available: Int64)
    /// Warnings the caller hasn't accepted.
    case needsConfirmation([DownloadWarning])
    /// optiq's environment, which carries `hf`, isn't installed yet.
    case downloaderMissing(String)
    case hfFailed(exit: String, detail: String)
    case verificationFailed([String])
    case noPendingDownload(String)
    case io(String)

    public var description: String {
        switch self {
        case .invalidRepo(let r): "“\(r)” isn't a Hugging Face model name (publisher/model)."
        case .invalidRevision(let r): "“\(r)” isn't a revision mlx-bar can pin."
        case .gated(let repo, let reason):
            "\(repo) is gated: accept its licence at https://huggingface.co/\(repo), then add a Hugging Face token in Settings.\(Self.hubSays(reason))"
        case .repoNotFound(let repo, let reason): "\(repo) isn't on the Hugging Face Hub, or is private.\(Self.hubSays(reason))"
        case .revisionNotFound(let repo, let rev, let reason): "\(repo) has no revision \(rev).\(Self.hubSays(reason))"
        case .rateLimited(let reason): "The Hugging Face Hub is limiting requests; try again in a few minutes.\(Self.hubSays(reason))"
        case .hub(let status, let reason): "The Hugging Face Hub answered \(status).\(Self.hubSays(reason))"
        case .network(let m): "Couldn't reach the Hugging Face Hub: \(m)"
        case .badListing(let m): "The Hub's file list couldn't be read: \(m)"
        case .unsafeFileName(let n): "The repo lists a file mlx-bar won't write: “\(n)”. Nothing was downloaded."
        case .nameCollision(let e): "A folder named “\(e)” is already in mlx-bar's models folder (names are compared ignoring case)."
        case .alreadyDownloaded(let p): "Already downloaded, at \(p)."
        case .alreadyRunning(let r): "\(r) is already downloading."
        case .notEnoughSpace(let needed, let available):
            "Not enough disk space: it needs \(MemoryUnits.label(needed)) free (the download plus 10%), and \(MemoryUnits.label(available)) is free."
        case .needsConfirmation(let w): w.map(\.description).joined(separator: " ")
        case .downloaderMissing(let p): "The downloader comes with optiq's environment, which isn't installed yet (\(p))."
        case .hfFailed(let exit, let detail): "The download \(exit): \(detail)"
        case .verificationFailed(let files):
            "\(files.count) file\(files.count == 1 ? "" : "s") didn't match the Hub's checksum (\(files.prefix(3).joined(separator: ", "))). They were removed; resuming downloads them again."
        case .noPendingDownload(let r): "There's no interrupted download of \(r) to resume."
        case .io(let m): m
        }
    }

    static func hubSays(_ reason: String?) -> String {
        guard let reason, !reason.isEmpty else { return "" }
        return " The Hub says: “\(reason)”"
    }
}

/// The result of the check, before anything is written.
public struct DownloadCheck: Sendable, Equatable {
    public var repo: String
    /// The commit.
    public var revision: String
    public var files: [HubFile]
    public var totalBytes: Int64
    /// `<publisher>--<model>`, and the `.partial` folder it's built in.
    public var folderName: String
    /// Finished files already in the `.partial` folder from an earlier run
    /// (a file cut off part-way starts again, so it doesn't count).
    public var bytesOnDisk: Int64
    /// The size plus 10%, less what's on disk.
    public var neededDiskBytes: Int64
    public var freeDiskBytes: Int64?
    /// From the Hub's config.json, kv_config.json and weight sizes.
    public var memorySpec: ModelMemorySpec?
    /// Its context cap on this Mac, or why it can't fit.
    public var memory: ContextCap?
    public var warnings: [DownloadWarning]
    public var gated: Bool

    /// Whether it fits mlx-bar's memory budget alone (it may still need the
    /// gate to ask when it loads, if other apps are using memory).
    public var fitsBudget: Bool {
        if case .fits = memory { return true }
        return memory == nil
    }
}

public enum DownloadPhase: String, Sendable, Codable, Equatable {
    case checking
    case downloading
    case verifying
    /// Removing hf's bookkeeping, marking the receipt and renaming.
    case finishing
    case complete
    /// Stopped by a quit, a crash or a lost connection; resumable.
    case interrupted
    case failed
    case cancelled
}

/// What the first-launch window and Settings show for one download.
public struct DownloadSnapshot: Sendable, Equatable, Identifiable {
    public var repo: String
    public var revision: String
    /// The `.partial` folder while it runs; the model's folder once complete.
    public var folder: URL
    public var phase: DownloadPhase
    /// Measured from the bytes on disk against the receipt (downloading), or
    /// bytes checked so far (verifying).
    public var bytesDone: Int64
    public var bytesTotal: Int64
    /// Over the last few seconds; nil until there's enough to say.
    public var bytesPerSecond: Double?
    public var error: DownloadError?
    public var startedAt: Date
    public var updatedAt: Date

    public var id: String { repo }
    public var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : 0 }
    public var isActive: Bool { [.checking, .downloading, .verifying, .finishing].contains(phase) }
    /// Seconds left at the current speed.
    public var secondsLeft: Double? {
        guard phase == .downloading, let s = bytesPerSecond, s > 0 else { return nil }
        return Double(max(0, bytesTotal - bytesDone)) / s
    }
}

/// An interrupted download found at launch, offered for resuming.
public struct PendingDownload: Sendable, Equatable, Identifiable {
    public var repo: String
    public var revision: String
    public var folder: URL
    /// What resuming keeps: the files already finished.
    public var bytesOnDisk: Int64
    public var bytesTotal: Int64
    public var id: String { repo }
}

public struct DownloadLaunchReport: Sendable, Equatable {
    /// "downloading" receipts: offered for resuming.
    public var pending: [PendingDownload] = []
    /// `.partial` folders removed: no readable receipt, or cancelled (R20).
    public var removed: [String] = []
}

extension ModelReceipt {
    /// The download was cancelled; the folder is about to go, and the next
    /// launch removes it if a crash stopped that.
    public static let cancelled = "cancelled"
}
