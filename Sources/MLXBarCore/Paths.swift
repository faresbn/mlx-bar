// SPDX-License-Identifier: Apache-2.0
//
// Where mlx-bar keeps everything it owns:
//
//   ~/Library/Application Support/mlx-bar/
//     config.json   settings
//     logs/         mlx-bar's and the engines' logs
//     engines/      optiq and oMLX, installed by mlx-bar (M1)
//     models/       models mlx-bar downloads (M4)
//     run/          the instance lock and the run records (0700)
//
// OptiQ Bar's `~/.optiq-bar` is never read or migrated: separate apps.
//
// `MLXBAR_DATA_DIR` overrides the base folder. Tests and the "test data
// folder" checks use it, so nothing they do touches the real one.

import Foundation

public enum AppPaths {
    public static let dataDirEnvironmentKey = "MLXBAR_DATA_DIR"

    public static var baseDir: URL {
        if let override = ProcessInfo.processInfo.environment[dataDirEnvironmentKey],
           !override.isEmpty {
            return URL(fileURLWithPath: expandTilde(override), isDirectory: true)
        }
        return defaultBaseDir
    }

    /// The real data folder, ignoring the override.
    public static var defaultBaseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mlx-bar", isDirectory: true)
    }

    public static var configURL: URL { baseDir.appendingPathComponent("config.json") }
    public static var logsDir: URL { baseDir.appendingPathComponent("logs", isDirectory: true) }
    public static var enginesDir: URL { baseDir.appendingPathComponent("engines", isDirectory: true) }
    public static var modelsDir: URL { baseDir.appendingPathComponent("models", isDirectory: true) }
    public static var runDir: URL { baseDir.appendingPathComponent("run", isDirectory: true) }

    /// Creates the base folder and its subfolders. The base and `run/` are
    /// owner-only (0700): run records and settings name processes and ports,
    /// and nothing else on the Mac needs to read them (plan §11, R2).
    public static func ensureLayout() throws {
        let fm = FileManager.default
        for dir in [baseDir, logsDir, enginesDir, modelsDir, runDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDir.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: runDir.path)
    }

    /// Log file for a model, named from its id so switching models leaves the
    /// previous model's log intact.
    public static func logURL(forModelID id: String) -> URL {
        logsDir.appendingPathComponent("\(slug(id)).log")
    }

    /// Filesystem-safe form of a model id, used for log filenames.
    public static func slug(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let mapped = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        return String(mapped)
    }

    public static func expandTilde(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == "~" { return home }
        return home + String(path.dropFirst(1))
    }

    /// Inverse of `expandTilde`, for display.
    public static func abbreviateTilde(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + String(path.dropFirst(home.count))
    }
}
