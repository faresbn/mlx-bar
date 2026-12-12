// SPDX-License-Identifier: Apache-2.0
//
// Entry point.
//
// Plain NSApplication rather than a SwiftUI `App`: this is a menu-bar app
// whose only window opens on demand. SwiftUI's scene types each bring a
// launch behaviour to fight (a `Window` wants to open at launch, a `Settings`
// scene can't be opened reliably from an AppKit status-item menu in an
// accessory app). AppDelegate owns an NSWindow hosting the SwiftUI
// SettingsView instead.
//
// `@main` on a type rather than top-level code in `main.swift`, because
// top-level code is not MainActor-isolated and AppDelegate is.

import AppKit
import MLXBarCore

@main
enum MLXBarMain {
    @MainActor
    static func main() {
        // The supervising helper (`mlx-bar --supervise …`) is this same
        // binary. Checked before anything else, so a helper never creates an
        // app or a menu-bar item (plan §11, R11). It never returns.
        if SupervisorHelper.isRequested() { SupervisorHelper.main() }

        // Read-only diagnostics, for inspecting discovery and flag derivation
        // from a terminal. Checked before NSApplication is touched so it
        // prints and exits without registering a status item.
        if CommandLine.arguments.contains("--probe") {
            Diagnostics.run()
            exit(0)
        }

        // One mlx-bar at a time (plan §11, R10). A second copy asks the first
        // to come forward, then quits without touching anything.
        try? AppPaths.ensureLayout()
        guard let lock = SingleInstanceLock.acquire() else {
            DistributedNotificationCenter.default().postNotificationName(
                SingleInstanceLock.showNotification, object: nil, userInfo: nil,
                deliverImmediately: true
            )
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate(instanceLock: lock)
        app.delegate = delegate
        app.run()
    }
}
