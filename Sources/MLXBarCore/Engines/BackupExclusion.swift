// SPDX-License-Identifier: Apache-2.0
//
// Keeping what can be fetched again out of Time Machine (plan §12, S5).
//
//   engines/  always excluded: it reinstalls from the lock files.
//   models/   excluded by default, since every download can be fetched again
//             from its receipt. "Back up downloaded models" in Settings
//             turns that off.
//
// macOS's own flag (`isExcludedFromBackup`, a sticky attribute on the folder)
// is the only record of the switch, so there's no setting to drift from it.
// The default is applied to models/ once; after that the switch decides.

import Foundation

public enum BackupExclusion {
    static let defaultsMarker = ".backup-defaults-applied"

    /// At launch: engines/ excluded, and models/ excluded the first time.
    public static func applyDefaults(baseDir: URL = AppPaths.baseDir) {
        let engines = baseDir.appendingPathComponent("engines", isDirectory: true)
        let models = baseDir.appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: engines, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        setExcluded(engines, true)
        let marker = engines.appendingPathComponent(defaultsMarker)
        if !FileManager.default.fileExists(atPath: marker.path) {
            setExcluded(models, true)
            FileManager.default.createFile(atPath: marker.path, contents: Data())
        }
    }

    static func excludeEngines(_ layout: EngineLayout) {
        setExcluded(layout.enginesDir, true)
    }

    /// The Settings switch: true backs downloaded models up.
    public static func setModelsBackedUp(_ backedUp: Bool, baseDir: URL = AppPaths.baseDir) {
        setExcluded(baseDir.appendingPathComponent("models", isDirectory: true), !backedUp)
    }

    public static func modelsAreBackedUp(baseDir: URL = AppPaths.baseDir) -> Bool {
        !isExcluded(baseDir.appendingPathComponent("models", isDirectory: true))
    }

    /// Read from the attribute itself: Foundation's resource values are
    /// cached and can answer with the value from before a change.
    public static func isExcluded(_ url: URL) -> Bool {
        getxattr(url.path, stickyAttribute, nil, 0, 0, 0) >= 0
    }

    /// What `isExcludedFromBackup` writes (`tmutil isexcluded` reads it too).
    static let stickyAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    static func setExcluded(_ url: URL, _ excluded: Bool) {
        var u = URL(fileURLWithPath: url.path, isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try? u.setResourceValues(values)
    }
}
