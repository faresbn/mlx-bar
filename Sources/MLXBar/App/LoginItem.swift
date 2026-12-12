// SPDX-License-Identifier: Apache-2.0
//
// "Open mlx-bar at login" (plan §6, §12 S2).
//
// AnythingLLM only works while mlx-bar is running, so after a restart you'd
// otherwise get "connection refused" until you remembered to open it. This
// uses macOS's standard login item (SMAppService), which shows in System
// Settings → Login Items. Opening at login starts no engine.
//
// A login item points at the app where it is, so it refuses to point into an
// iCloud-synced folder (plan §11, R31): an app run from there can stall on
// launch while iCloud brings its files back.

import Foundation
import ServiceManagement

enum LoginItem {
    /// Why the login item can't be turned on from where the app is now, or
    /// nil when it can.
    static var blockedReason: String? {
        let app = Bundle.main.bundleURL
        if isInICloud(app) {
            return "mlx-bar is running from an iCloud-synced folder. Move it to Applications first; a login item there would launch it from iCloud."
        }
        return nil
    }

    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Turns the login item on or off. Returns an error message on failure.
    @discardableResult
    static func set(_ on: Bool) -> String? {
        if on, let reason = blockedReason { return reason }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return "Couldn't change the login item: \(error.localizedDescription)"
        }
    }

    /// iCloud Drive itself, or Desktop and Documents when they're synced.
    static func isInICloud(_ url: URL) -> Bool {
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]), values.isUbiquitousItem == true {
            return true
        }
        let path = url.resolvingSymlinksInPath().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.contains("/Library/Mobile Documents/")
            || path.hasPrefix(home + "/Documents/")
            || path.hasPrefix(home + "/Desktop/")
    }
}
