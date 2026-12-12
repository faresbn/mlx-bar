// SPDX-License-Identifier: Apache-2.0
//
// "Move to Trash" for a model folder: the riskiest thing the registry does to
// your files (plan §11, R6). Right before moving anything it re-checks the
// exact path:
//
// - the path itself must be a real folder, not a link: mlx-bar never follows
//   a link to remove what it points at
// - its fully resolved path must be the one the scan recorded, so a folder
//   swapped for a link (or a parent swapped for one) since the scan is refused
// - that resolved path must be strictly inside a connected source (or
//   mlx-bar's own folder), never the source folder itself
// - the folder must still be what you were shown: same flag, same size
//
// Everything goes to the Trash, so it's recoverable. Nothing is ever removed
// automatically; the UI confirms first, naming the folder and its size.

import Foundation

/// Moves a folder to the Trash and returns where it went. Injected so tests
/// use a fixture "Trash" inside the repo instead of the real one.
public typealias RegistryTrasher = @Sendable (URL) throws -> URL?

public enum ModelTrash {
    public static let systemTrash: RegistryTrasher = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }

    /// The re-checks above. Returns the URL to move, or why not.
    static func check(
        location: ModelLocation,
        recordedRealPath: String,
        connectedRoots: [String],
        expectedHealth: ModelHealth,
        expectedSize: Int64,
        reinspect: (String) -> (ModelHealth, Int64)
    ) -> Result<URL, ModelTrashRefusal> {
        let path = location.path
        switch RegistryFiles.kind(path) {
        case .missing: return .failure(.missing(path))
        case .symlink: return .failure(.isLink(path))
        case .directory: break
        case .file, .other: return .failure(.changedSinceScan(path))
        }
        guard let real = RegistryFiles.realPath(path) else { return .failure(.missing(path)) }
        guard real == recordedRealPath else { return .failure(.isLink(path)) }

        let roots = connectedRoots.compactMap(RegistryFiles.realPath)
        if roots.contains(real) { return .failure(.isSourceRoot(path)) }
        guard roots.contains(where: { RegistryFiles.isStrictlyInside(real, $0) }) else {
            return .failure(.outsideConnectedSources(path))
        }

        let (health, size) = reinspect(path)
        guard sameFlag(health, expectedHealth), size == expectedSize else {
            return .failure(.changedSinceScan(path))
        }
        return .success(URL(fileURLWithPath: path, isDirectory: true))
    }

    /// Same kind of flag; the wording inside can change with the clock.
    static func sameFlag(_ a: ModelHealth, _ b: ModelHealth) -> Bool { a.label == b.label }

    static func move(_ url: URL, trasher: RegistryTrasher) -> Result<ModelTrashOutcome, ModelTrashRefusal> {
        do {
            let to = try trasher(url)
            return .success(ModelTrashOutcome(path: url.path, trashedTo: to?.path))
        } catch {
            return .failure(.failed(error.localizedDescription))
        }
    }
}
