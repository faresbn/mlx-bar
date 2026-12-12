// SPDX-License-Identifier: Apache-2.0
//
// Where the engines live, inside mlx-bar's data folder:
//
//   engines/
//     python/              the private Python 3.13 (uv's managed install)
//     cache/               uv's download cache, Python downloads and temp
//                          files; emptied after every install
//     uv-home/             config, data and tool folders uv is pointed at, so
//                          it reads no user config and writes nowhere else
//     bin/                 the stable `optiq` and `omlx` launchers that
//                          "Make available in Terminal" links to
//     toolchains/rust/     only if a package ever has to be built from source
//     optiq/
//       current            names the version folder in use, e.g. "0.8.2"
//       0.8.2/             the environment: bin/optiq, plus mlx-bar's
//                          install record and the lock it was built from
//       home/              OPTIQ_HOME, so optiq never reads or writes ~/.optiq
//       installing.json    present only while an install runs (R19)
//     omlx/
//       current, 0.7.3/, home/ (OMLX_BASE_PATH), installing.json
//
// One copy of each engine (Fares, 2026-11-15). Two version folders exist
// only during an update. A Python environment can't be moved once built (its
// scripts name their own path), so a repair of the same version builds in
// `0.8.2-1` beside `0.8.2`, and the next one back in `0.8.2`. `current`
// names the folder, and the install record inside says the version.

import Foundation

public struct EngineInstallRecord: Codable, Sendable, Equatable {
    public var engine: EngineID
    public var version: String
    public var folder: String
    public var python: String
    /// sha256 of the lock file the environment was built from.
    public var lockSHA256: String
    public var installedAt: Date
}

/// Written before an install starts and removed only once it has finished,
/// so the next launch can tell an interrupted install from a finished one
/// (plan §11, R19).
public struct EngineInstallMarker: Codable, Sendable, Equatable {
    public var operation: EngineOperation
    public var version: String
    /// The folder being built. Never the one `current` names.
    public var folder: String
    public var startedAt: Date
}

public struct EngineLayout: Sendable {
    public let enginesDir: URL

    public init(enginesDir: URL = AppPaths.enginesDir) {
        self.enginesDir = enginesDir
    }

    public var pythonDir: URL { enginesDir.appendingPathComponent("python", isDirectory: true) }
    public var cacheDir: URL { enginesDir.appendingPathComponent("cache", isDirectory: true) }
    public var uvCacheDir: URL { cacheDir.appendingPathComponent("uv", isDirectory: true) }
    public var uvHomeDir: URL { enginesDir.appendingPathComponent("uv-home", isDirectory: true) }
    public var binDir: URL { enginesDir.appendingPathComponent("bin", isDirectory: true) }
    public var rustDir: URL { enginesDir.appendingPathComponent("toolchains/rust", isDirectory: true) }

    public func root(_ engine: EngineID) -> URL {
        enginesDir.appendingPathComponent(engine.rawValue, isDirectory: true)
    }
    public func home(_ engine: EngineID) -> URL {
        root(engine).appendingPathComponent("home", isDirectory: true)
    }
    public func folder(_ engine: EngineID, _ name: String) -> URL {
        root(engine).appendingPathComponent(name, isDirectory: true)
    }
    public func pointerURL(_ engine: EngineID) -> URL { root(engine).appendingPathComponent("current") }
    public func markerURL(_ engine: EngineID) -> URL { root(engine).appendingPathComponent("installing.json") }
    public static let recordName = "mlx-bar-install.json"
    public static let lockCopyName = "mlx-bar.lock.txt"

    // MARK: - The pointer

    /// The folder `current` names, if it names a plain folder name.
    public func currentFolderName(_ engine: EngineID) -> String? {
        guard let raw = try? String(contentsOf: pointerURL(engine), encoding: .utf8) else { return nil }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isFolderName(name) else { return nil }
        return name
    }

    public func currentFolder(_ engine: EngineID) -> URL? {
        currentFolderName(engine).map { folder(engine, $0) }
    }

    /// The engine's entry point in the current folder, if it's there and
    /// executable. EngineLocator in the app reads the same layout.
    public func currentExecutable(_ engine: EngineID, name: String? = nil) -> URL? {
        guard let dir = currentFolder(engine) else { return nil }
        let exe = dir.appendingPathComponent("bin").appendingPathComponent(name ?? engine.rawValue)
        return FileManager.default.isExecutableFile(atPath: exe.path) ? exe : nil
    }

    /// Moves the pointer in one step: written beside, then renamed over.
    public func setCurrent(_ engine: EngineID, folderName: String) throws {
        precondition(Self.isFolderName(folderName))
        let tmp = root(engine).appendingPathComponent(".current.tmp")
        try Data((folderName + "\n").utf8).write(to: tmp)
        guard rename(tmp.path, pointerURL(engine).path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func isFolderName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".." && !name.hasPrefix(".")
            && name != "home" && name != "current"
    }

    // MARK: - Version folders

    /// Version folders on disk (anything named like one, with or without a
    /// record).
    public func versionFolders(_ engine: EngineID) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root(engine).path)) ?? []
        return names.filter { name in
            var isDir: ObjCBool = false
            return Self.isFolderName(name) && name != "installing.json"
                && FileManager.default.fileExists(atPath: folder(engine, name).path, isDirectory: &isDir) && isDir.boolValue
        }.sorted()
    }

    /// A folder name for building `version` beside whatever is there.
    public func newFolderName(_ engine: EngineID, version: String) -> String {
        let taken = Set(versionFolders(engine))
        if !taken.contains(version) { return version }
        var k = 1
        while taken.contains("\(version)-\(k)") { k += 1 }
        return "\(version)-\(k)"
    }

    // MARK: - Records

    public func record(_ engine: EngineID, folderName: String) -> EngineInstallRecord? {
        let url = folder(engine, folderName).appendingPathComponent(Self.recordName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder.decode(EngineInstallRecord.self, from: data)
    }

    public func currentRecord(_ engine: EngineID) -> EngineInstallRecord? {
        currentFolderName(engine).flatMap { record(engine, folderName: $0) }
    }

    public func writeRecord(_ record: EngineInstallRecord) throws {
        let url = folder(record.engine, record.folder).appendingPathComponent(Self.recordName)
        try Self.encoder.encode(record).write(to: url, options: .atomic)
    }

    public func marker(_ engine: EngineID) -> EngineInstallMarker? {
        let url = markerURL(engine)
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let m = try? Self.decoder.decode(EngineInstallMarker.self, from: data) { return m }
        setAside(url)   // R20: kept, not deleted
        return nil
    }

    public func writeMarker(_ marker: EngineInstallMarker, for engine: EngineID) throws {
        try FileManager.default.createDirectory(at: root(engine), withIntermediateDirectories: true)
        try Self.encoder.encode(marker).write(to: markerURL(engine), options: .atomic)
    }

    public func removeMarker(_ engine: EngineID) {
        try? FileManager.default.removeItem(at: markerURL(engine))
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }
    static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    // MARK: - Sizes

    /// Bytes on disk under a folder, counting each file's allocation. APFS
    /// clones count in full here, so this overstates what two environments
    /// sharing files really take; see the install report for the measured
    /// figure.
    public static func allocatedSize(of url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let v = try? file.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            total += Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0)
        }
        return total
    }
}
