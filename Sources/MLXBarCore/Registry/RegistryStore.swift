// SPDX-License-Identifier: Apache-2.0
//
// The registry's two files in mlx-bar's data folder (plan §12, O6):
//
//   registry.json       the last scan of every source, so the menu is ready
//                       at launch without rescanning. Disposable: it's
//                       rebuilt by the next scan.
//   model-choices.json  your decisions: category corrections and which
//                       models' code you allowed (R3). Kept apart from the
//                       cache so a bad cache never costs you a choice.
//
// Both are written atomically, owner-only (0600). An unreadable file is set
// aside with a timestamp, never deleted, and defaults are used (R20).

import Foundation
import os

struct RegistryCache: Codable, Sendable {
    static let currentVersion = 1
    var version: Int = RegistryCache.currentVersion
    var scans: [SourceScan] = []
}

struct RegistryChoicesFile: Codable, Sendable {
    static let currentVersion = 1
    var version: Int = RegistryChoicesFile.currentVersion
    var choices: RegistryChoices = RegistryChoices()
}

enum RegistryStore {
    static let cacheName = "registry.json"
    static let choicesName = "model-choices.json"
    private static let log = Logger(subsystem: "io.github.faresbn.mlx-bar", category: "registry")

    static func loadCache(dataDir: URL) -> RegistryCache {
        let url = dataDir.appendingPathComponent(cacheName)
        guard let cache: RegistryCache = load(url) else { return RegistryCache() }
        // An older or newer layout is rebuilt rather than misread.
        return cache.version == RegistryCache.currentVersion ? cache : RegistryCache()
    }

    static func saveCache(_ cache: RegistryCache, dataDir: URL) {
        save(cache, to: dataDir.appendingPathComponent(cacheName))
    }

    static func loadChoices(dataDir: URL) -> RegistryChoices {
        let file: RegistryChoicesFile? = load(dataDir.appendingPathComponent(choicesName))
        return file?.choices ?? RegistryChoices()
    }

    static func saveChoices(_ choices: RegistryChoices, dataDir: URL) {
        save(RegistryChoicesFile(choices: choices), to: dataDir.appendingPathComponent(choicesName))
    }

    // MARK: -

    private static func load<T: Decodable>(_ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let aside = setAside(url)
            log.error("\(url.lastPathComponent, privacy: .public) unreadable; set aside as \(aside?.lastPathComponent ?? "nothing", privacy: .public), using defaults")
            return nil
        }
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(value).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            log.error("failed to save \(url.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
