// SPDX-License-Identifier: Apache-2.0
//
// App lifecycle: bring up services, install the menu bar, and manage the
// on-demand Settings window.
//
// Follows oMLX's AppDelegate in outline (menu-bar first, accessory activation
// policy, a Dock icon only while a window is visible, signal handlers
// installed at launch). Like oMLX, and unlike OptiQ Bar, engines always stop
// when mlx-bar quits: there is no keep-serving option.

import AppKit
import MLXBarCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var services: AppServices!
    private var menubar: MenubarController!
    private var window: NSWindow?
    /// Held for the life of the process; the kernel releases it on exit.
    private let instanceLock: SingleInstanceLock

    init(instanceLock: SingleInstanceLock) {
        self.instanceLock = instanceLock
        super.init()
    }

    // MARK: - Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Regular at launch, accessory once the status item is registered.
        // Combining LSUIElement with a runtime switch to .accessory has been
        // observed to make ControlCenter silently drop the status item, so the
        // Info.plist deliberately omits LSUIElement (noted in oMLX's Info.plist).
        NSApp.setActivationPolicy(.regular)

        let isFirstRun = !AppConfigStore.hasStoredConfig

        services = AppServices()
        services.asker.registerNotifications()
        services.bootstrap()

        menubar = MenubarController(
            services: services,
            openSettings: { [weak self] section in self?.presentSettings(section) },
            requestQuit: { NSApp.terminate(nil) }
        )

        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.accessory)
        }

        installSignalHandlers()

        // A second copy of mlx-bar asks this one to come forward.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(showRequested),
            name: SingleInstanceLock.showNotification,
            object: nil
        )

        if isFirstRun { AppConfigStore.save(services.config) }
        services.refreshApple()
        // No answer yet on how to start: show the first-launch window, and
        // start installing the engines at once (plan §6).
        if services.needsFirstLaunch {
            services.installEnginesIfMissing()
            presentFirstLaunch()
        }
    }

    @objc private func showRequested() {
        if services.needsFirstLaunch { presentFirstLaunch() } else { presentSettings(nil) }
    }

    // MARK: - First-launch window

    private var firstLaunchWindow: NSWindow?

    func presentFirstLaunch() {
        if let window = firstLaunchWindow {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let view = FirstLaunchView(close: { [weak self] in self?.firstLaunchWindow?.close() })
            .environment(services)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Welcome to mlx-bar"
        window.styleMask = [.titled, .closable]
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        firstLaunchWindow = window
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// SIGTERM, SIGINT and SIGHUP stop the engines before the app goes.
    private func installSignalHandlers() {
        SignalHandlers.shared.install { [weak self] in
            guard let self, let services = self.services else { return false }
            // Stop every supervised process now, hard after 5 s (R21). The
            // helpers would do it anyway once mlx-bar is gone.
            _ = SupervisorSweep.stopAll(grace: 5)
            _ = services
            return true
        }
    }

    // MARK: - Settings window

    /// Created lazily and reused. Showing it brings back the Dock icon;
    /// closing it drops back to accessory so the app stays menu-bar first.
    func presentSettings(_ section: SettingsSection?) {
        if let section { services.requestedSection = section }

        if let window {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }

        let root = SettingsView().environment(services)
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.title = "mlx-bar Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window

        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Termination

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Menu-bar first: closing the Settings window is not quitting.
        false
    }

    /// Quitting stops every engine first (plan §1): engines never outlive
    /// mlx-bar. Bounded at 10 s; the helpers finish the job if it's cut off.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let services else { return .terminateNow }
        // Whichever comes first: the stop, or 10 s. A task group would wait
        // for the stop regardless (consultation 7).
        let reply = QuitReply(sender)
        Task { @MainActor in
            await services.stopEverything()
            reply.send()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            reply.send()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Backstop: anything still supervised is stopped before exit.
        _ = SupervisorSweep.stopAll(grace: 5)
    }
}

// MARK: - NSWindowDelegate

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        // Back to menu-bar only. Deferred so the close animation finishes
        // before the Dock icon disappears.
        DispatchQueue.main.async {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

/// Replies to the quit once, from whichever path gets there first.
@MainActor
final class QuitReply {
    private let app: NSApplication
    private var sent = false
    init(_ app: NSApplication) { self.app = app }
    func send() {
        guard !sent else { return }
        sent = true
        app.reply(toApplicationShouldTerminate: true)
    }
}
