// SPDX-License-Identifier: Apache-2.0
//
// Walks one source folder and inspects every model folder in it, whatever
// its layout:
//
//   <root>/<publisher>/<model>/          LM Studio, oMLX's two-level folders
//   <root>/<publisher>--<model>/         mlx-bar's own downloads
//   <root>/<model>/                      oMLX's flat folders, any folder
//   <root>/models--<publisher>--<model>/ a Hugging Face cache entry:
//       refs/main → snapshots/<sha>/ (links into blobs/, followed to the
//       real files)
//
// Read only, and safe to run off the main thread: it touches no shared
// state. A folder whose files haven't changed since the last scan reuses
// that scan's inspection, so a rescan of an unchanged source is a stat of
// each file.

import Foundation

struct ScannedFolder: Codable, Hashable, Sendable {
    var location: ModelLocation
    var clientID: String
    var publisher: String?
    var name: String
    /// The exact resolved path of `location.modelRoot`.
    var key: ModelKey
    /// The exact resolved path of `location.path` at scan time, which "Move
    /// to Trash" re-checks (R6).
    var locationRealPath: String
    var inspection: FolderInspection
    /// Of `location.path`, to decide whether the next scan can reuse this.
    var reuseFingerprint: String
}

struct SourceScan: Codable, Hashable, Sendable {
    var id: SourceID
    var kind: SourceKind
    var status: SourceStatus
    var scannedAt: Date
    var folders: [ScannedFolder]
}

enum SourceScanner {
    struct Options: Sendable {
        var now: Date
        var incompleteWindow: TimeInterval
    }

    static func scan(_ id: SourceID, kind: SourceKind, previous: SourceScan?, options: Options) -> SourceScan {
        let root = id.path
        guard let st = RegistryFiles.statFollowing(root) else {
            // Keep what was there, shown as unavailable, until it comes back.
            return SourceScan(id: id, kind: kind, status: .missing, scannedAt: options.now, folders: previous?.folders ?? [])
        }
        guard st.isDirectory else {
            return SourceScan(id: id, kind: kind, status: .unreadable("Not a folder."), scannedAt: options.now, folders: [])
        }
        guard (try? FileManager.default.contentsOfDirectory(atPath: root)) != nil else {
            return SourceScan(id: id, kind: kind, status: .unreadable("mlx-bar can't read this folder."), scannedAt: options.now, folders: previous?.folders ?? [])
        }

        let reuse = Dictionary((previous?.folders ?? []).map { ($0.location.path, $0) }, uniquingKeysWith: { a, _ in a })
        var folders: [ScannedFolder] = []
        for entry in locate(root: root, kind: kind) {
            folders.append(inspect(entry, sourceID: id, kind: kind, reuse: reuse[entry.path], options: options))
        }
        return SourceScan(id: id, kind: kind, status: .available, scannedAt: options.now, folders: folders)
    }

    /// How many ready, incomplete or broken models a folder holds, for
    /// deciding whether to offer it. Stops counting at `limit`.
    static func modelCount(at path: String, kind: SourceKind, options: Options, limit: Int = 50) -> Int {
        guard RegistryFiles.isDirectory(path) else { return 0 }
        var count = 0
        for entry in locate(root: path, kind: kind) {
            let folder = inspect(entry, sourceID: SourceID(path: path), kind: kind, reuse: nil, options: options)
            switch folder.inspection.health {
            case .ready, .incomplete, .broken: count += 1
            case .empty, .notSure: break
            }
            if count >= limit { break }
        }
        return count
    }

    // MARK: - Layouts

    struct Entry: Sendable {
        var path: String
        var layout: ModelFolderLayout
        var publisher: String?
        var name: String
    }

    static let modelMarkers: Set<String> = [
        "config.json", "model.safetensors.index.json", "adapter_config.json", "modules.json", FolderInspector.receiptName,
    ]

    static func looksLikeModel(_ path: String) -> Bool {
        RegistryFiles.entries(path).contains { name in
            modelMarkers.contains(name)
                || [".safetensors", ".gguf", ".npz", ".bin"].contains(where: name.lowercased().hasSuffix)
                || FolderInspector.partialSuffixes.contains(where: name.hasSuffix)
        }
    }

    static func isCacheEntry(_ name: String, _ path: String) -> Bool {
        guard name.hasPrefix("models--") else { return false }
        return ["snapshots", "blobs", "refs"].contains { RegistryFiles.isDirectory(RegistryFiles.join(path, $0)) }
    }

    /// `publisher--model` → ("publisher", "model"); a name without `--` has
    /// no publisher.
    static func split(_ name: String) -> (publisher: String?, name: String) {
        guard let range = name.range(of: "--") else { return (nil, name) }
        let pub = String(name[..<range.lowerBound])
        let rest = String(name[range.upperBound...])
        return pub.isEmpty || rest.isEmpty ? (nil, name) : (pub, rest)
    }

    static func locate(root: String, kind: SourceKind) -> [Entry] {
        // A source that is itself one model folder.
        if kind != .huggingFaceCache, looksLikeModel(root) {
            let name = (root as NSString).lastPathComponent
            return [Entry(path: root, layout: .flat, publisher: nil, name: name)]
        }

        var out: [Entry] = []
        // `.partial` folders are downloads still running (M4's downloader);
        // they appear once they're complete and renamed into place.
        for name in RegistryFiles.entries(root) where !name.hasPrefix(".") && !(kind == .mlxBar && name.hasSuffix(".partial")) {
            let path = RegistryFiles.join(root, name)
            guard RegistryFiles.isDirectory(path) else { continue }

            if isCacheEntry(name, path) {
                let parts = split(String(name.dropFirst("models--".count)))
                out.append(Entry(path: path, layout: .huggingFaceCache, publisher: parts.publisher, name: parts.name))
                continue
            }
            // A Hugging Face cache holds only `models--…` entries that matter
            // here (and datasets, spaces, locks and the shared blob store).
            if kind == .huggingFaceCache { continue }

            let visible = RegistryFiles.entries(path).filter { !$0.hasPrefix(".") }
            let subfolders = visible.filter { RegistryFiles.isDirectory(RegistryFiles.join(path, $0)) }
            if visible.isEmpty || looksLikeModel(path) || subfolders.isEmpty {
                let parts = split(name)
                out.append(Entry(
                    path: path,
                    layout: parts.publisher == nil ? .flat : .mlxBar,
                    publisher: parts.publisher,
                    name: parts.name
                ))
                continue
            }
            // A publisher folder.
            for sub in subfolders {
                out.append(Entry(path: RegistryFiles.join(path, sub), layout: .publisherModel, publisher: name, name: sub))
            }
        }
        return out
    }

    // MARK: - One folder

    static func inspect(_ entry: Entry, sourceID: SourceID, kind: SourceKind, reuse: ScannedFolder?, options: Options) -> ScannedFolder {
        let fingerprint = FolderInspector.fingerprint(of: entry.path)
        if let reuse, reuse.reuseFingerprint == fingerprint {
            switch reuse.inspection.health {
            case .incomplete: break     // time matters: check again
            default: return reuse
            }
        }

        var modelRoot = entry.path
        var inspection: FolderInspection
        let baseID = entry.publisher.map { "\($0)/\(entry.name)" } ?? entry.name

        if entry.layout == .huggingFaceCache {
            let cache = inspectCacheEntry(entry, clientID: baseID, options: options)
            modelRoot = cache.modelRoot
            inspection = cache.inspection
        } else {
            inspection = FolderInspector.inspect(entry.path, context: ModelInspectionContext(
                clientID: baseID, publisher: entry.publisher ?? "", name: entry.name,
                now: options.now, incompleteWindow: options.incompleteWindow
            ))
        }

        var clientID = baseID
        // A receipt names the model only for mlx-bar's own downloads: in its
        // own folder, in its `publisher--model` layout, and agreeing with the
        // folder name. Anywhere else a receipt is just a file someone could
        // have written, and must not let a folder pose as another model.
        if kind == .mlxBar, entry.layout == .mlxBar,
           let repo = inspection.receiptRepo, !repo.isEmpty,
           repo.lowercased() == baseID.lowercased() {
            clientID = repo
        }
        if clientID != baseID, var facts = inspection.facts {
            facts = DiscoveredModel(
                id: clientID, publisher: facts.publisher, name: facts.name, path: facts.path,
                weightsBytes: facts.weightsBytes, hasMTP: facts.hasMTP, kvPlan: facts.kvPlan, moe: facts.moe,
                hasVision: facts.hasVision, audio: facts.audio, template: facts.template, isOptiQ: facts.isOptiQ,
                quant: facts.quant, attention: facts.attention, modelType: facts.modelType, nativeContext: facts.nativeContext
            )
            inspection.facts = facts
        }

        return ScannedFolder(
            location: ModelLocation(
                sourceID: sourceID, sourceKind: kind, path: entry.path, modelRoot: modelRoot, layout: entry.layout
            ),
            clientID: clientID,
            publisher: entry.publisher,
            name: entry.name,
            key: ModelKey(path: RegistryFiles.realPath(modelRoot) ?? modelRoot),
            locationRealPath: RegistryFiles.realPath(entry.path) ?? entry.path,
            inspection: inspection,
            reuseFingerprint: fingerprint
        )
    }

    /// A Hugging Face cache entry: pick the snapshot (`refs/main`, else
    /// `refs/master`, else the only or newest one, as oMLX does) and inspect
    /// it with links followed. An entry whose data is there but whose
    /// snapshot names nothing is Broken: the two copies trashed on 15 Nov.
    static func inspectCacheEntry(_ entry: Entry, clientID: String, options: Options) -> (modelRoot: String, inspection: FolderInspection) {
        let snapshots = RegistryFiles.join(entry.path, "snapshots")
        let blobs = RegistryFiles.join(entry.path, "blobs")

        var snapshot: String?
        for ref in ["main", "master"] {
            if let sha = (try? String(contentsOfFile: RegistryFiles.join(entry.path, "refs/\(ref)"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !sha.isEmpty {
                let candidate = RegistryFiles.join(snapshots, sha)
                if RegistryFiles.isDirectory(candidate) { snapshot = candidate; break }
            }
        }
        if snapshot == nil {
            let all = RegistryFiles.entries(snapshots).filter { !$0.hasPrefix(".") }
                .map { RegistryFiles.join(snapshots, $0) }.filter(RegistryFiles.isDirectory)
            snapshot = all.max { (RegistryFiles.statFollowing($0)?.modified ?? .distantPast) < (RegistryFiles.statFollowing($1)?.modified ?? .distantPast) }
        }

        let blobFiles = RegistryFolderWalker.walk(blobs).files
        let partials = blobFiles.filter { f in FolderInspector.partialSuffixes.contains { f.name.hasSuffix($0) } }.map(\.relativePath)
        let dataBytes = blobFiles.filter { f in !FolderInspector.partialSuffixes.contains { f.name.hasSuffix($0) } }
            .reduce(Int64(0)) { $0 + $1.size }

        let snapshotHasFiles = snapshot.map { !RegistryFolderWalker.walk($0).files.filter { !$0.isHidden }.isEmpty } ?? false
        if let snapshot, snapshotHasFiles {
            let inspection = FolderInspector.inspect(snapshot, context: ModelInspectionContext(
                clientID: clientID, publisher: entry.publisher ?? "", name: entry.name,
                now: options.now, incompleteWindow: options.incompleteWindow, extraPartials: partials
            ))
            return (snapshot, inspection)
        }

        let health: ModelHealth
        if !partials.isEmpty {
            health = .incomplete("Still being downloaded: \(partials.count) partial file\(partials.count == 1 ? "" : "s") in the cache.")
        } else if dataBytes > 0 {
            health = .broken("Downloaded data is there (\(RegistrySizes.label(dataBytes))), but no file names point to it: its snapshot is empty.")
        } else {
            health = .empty
        }
        let inspection = FolderInspection(
            health: health, sizeBytes: dataBytes, files: [], weightIDs: [], weightSizes: [],
            configHash: nil, newestModification: RegistryFiles.statFollowing(entry.path)?.modified,
            code: nil, inputs: ModelCategoryInputs(name: entry.name), facts: nil, receiptRepo: nil,
            fingerprint: FolderInspector.fingerprint(blobFiles)
        )
        return (snapshot ?? entry.path, inspection)
    }
}
