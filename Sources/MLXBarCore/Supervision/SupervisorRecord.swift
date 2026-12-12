// SPDX-License-Identifier: Apache-2.0
//
// The run record a supervising helper keeps in `run/` (plan §5, "Supervising
// helper"; §11, R2).
//
// One file per helper, `run/supervised-<id>.json`. It holds process IDs and
// start times, a label and, for engines, which engine and version the
// process runs, so an old engine is never mistaken for the new one during an
// update. It never holds a key, an argument list or an environment: keys
// travel only in the child's environment (EngineKey).
//
// Owner-only: the file is 0600 and `run/` is 0700.

import Foundation

public struct SupervisorRecord: Codable, Sendable, Equatable {
    public static let schema = 1

    public var schema: Int
    public var id: String
    /// What the process is, for diagnostics: "install optiq 0.8.2".
    public var label: String
    public var engine: EngineID?
    public var engineVersion: String?
    public var helper: ProcessIdentity
    /// mlx-bar, whose exit stops everything this helper supervises.
    public var parent: ProcessIdentity
    /// The supervised process. It leads its own process group, so its pid is
    /// also the group's id. Nil until the helper has started it.
    public var child: ProcessIdentity?

    public init(
        id: String, label: String, engine: EngineID?, engineVersion: String?,
        helper: ProcessIdentity, parent: ProcessIdentity, child: ProcessIdentity? = nil
    ) {
        self.schema = SupervisorRecord.schema
        self.id = id
        self.label = label
        self.engine = engine
        self.engineVersion = engineVersion
        self.helper = helper
        self.parent = parent
        self.child = child
    }
}

public enum SupervisorRecordStore {
    public static let prefix = "supervised-"

    public static func url(id: String, runDir: URL) -> URL {
        runDir.appendingPathComponent("\(prefix)\(id).json")
    }

    /// Creates `run/` owner-only if needed, then writes the record atomically
    /// and owner-only.
    public static func write(_ record: SupervisorRecord, runDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: runDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runDir.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        let url = url(id: record.id, runDir: runDir)
        // Written to a temporary owner-only file, then renamed over the old
        // one, so the record is never briefly readable by others or half
        // written.
        let tmp = runDir.appendingPathComponent(".\(prefix)\(record.id).tmp")
        fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: tmp)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        if rename(tmp.path, url.path) != 0 {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    public static func remove(id: String, runDir: URL) {
        try? FileManager.default.removeItem(at: url(id: id, runDir: runDir))
    }

    /// Every record in `run/`. A record that can't be read is set aside with
    /// a timestamp, never deleted (plan §11, R20).
    public static func all(runDir: URL) -> [SupervisorRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runDir.path)) ?? []
        var out: [SupervisorRecord] = []
        for name in names.sorted() where name.hasPrefix(prefix) && name.hasSuffix(".json") && !name.contains(".corrupt-") {
            let url = runDir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url) else { continue }
            if let record = try? JSONDecoder().decode(SupervisorRecord.self, from: data) {
                out.append(record)
            } else {
                setAside(url)
            }
        }
        return out
    }
}
