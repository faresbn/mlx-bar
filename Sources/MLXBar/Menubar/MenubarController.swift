// SPDX-License-Identifier: Apache-2.0
//
// Derived from oMLX (https://github.com/jundot/omlx), Apache-2.0,
//   apps/omlx-mac/Sources/Menubar/MenubarController.swift
//   Copyright 2025 oMLX contributors
//
// Changes from the original:
//   • Model actions go to mlx-bar's serving core (load and unload through
//     the memory gate) instead of oMLX's /admin/api/models/{id}/load|unload.
//   • The menu shows the front door's address, each resident model with its
//     memory and context cap, the last error, and Copy Diagnostics (plan §5).
//   • Serving-stats, metric-glyph, system-stats, visibility-watcher and
//     update-check items removed.
//   • Localisation catalog lookups replaced with plain strings.
//
// Kept from the original: refresh on `menuWillOpen`, editing the live menu
// in place, and a status item whose glyph says whether anything is loaded.

import AppKit
import MLXBarCore
import SwiftUI

@MainActor
final class MenubarController: NSObject {
    private let services: AppServices
    private let openSettingsWindow: (SettingsSection?) -> Void
    private let requestQuit: () -> Void

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var refreshTask: Task<Void, Never>?

    init(services: AppServices, openSettings: @escaping (SettingsSection?) -> Void, requestQuit: @escaping () -> Void) {
        self.services = services
        self.openSettingsWindow = openSettings
        self.requestQuit = requestQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        statusItem.menu = menu
        statusItem.button?.setAccessibilityLabel("mlx-bar")
        menu.autoenablesItems = false
        menu.delegate = self
        rebuild()

        NotificationCenter.default.addObserver(self, selector: #selector(errorChanged),
                                               name: AppServices.errorDidChangeNotification, object: services)
        NotificationCenter.default.addObserver(self, selector: #selector(stateChanged),
                                               name: AppAsker.questionsDidChange, object: nil)
        // Follow the serving core's snapshots for the icon.
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refreshIcon()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Building

    private func rebuild() {
        menu.removeAllItems()
        let snapshot = services.servingSnapshot

        // The front door.
        if let problem = services.frontDoorProblem {
            menu.addItem(disabled("Not serving", color: .systemRed))
            menu.addItem(disabled(problem, small: true))
        } else {
            menu.addItem(disabled("Serving at \(services.config.baseURL)", color: .labelColor))
            menu.addItem(item("Copy Address", #selector(copyAddress), "link"))
        }
        menu.addItem(.separator())

        // What's loaded.
        if let loading = snapshot.loading {
            menu.addItem(disabled("Loading \(short(loading))…", color: .systemBlue))
        }
        if snapshot.resident.isEmpty, snapshot.loading == nil {
            menu.addItem(disabled("Nothing loaded", color: .secondaryLabelColor))
        }
        for model in snapshot.resident where model.id != snapshot.loading {
            // An engine's measured footprint is the model's own only when it's
            // the engine's only model (running check, 2026-11-16).
            let alone = snapshot.resident.filter { $0.engine == model.engine }.count == 1
            let memory = MemoryUnits.label(alone ? max(model.reservation, model.measured ?? 0) : model.reservation)
            let context = model.contextCap > 0 ? ", \(model.contextCap / 1024)K context" : ""
            let row = NSMenuItem(title: "\(short(model.id)) — \(memory)\(context)", action: #selector(unloadModel(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = model.id
            row.toolTip = "Click to unload \(model.id)."
            row.state = .on
            menu.addItem(row)
        }
        menu.addItem(disabled("Memory: \(MemoryUnits.label(snapshot.counted)) of \(MemoryUnits.label(snapshot.budget)) budget", small: true))

        // Every model.
        let models = NSMenuItem(title: "Models", action: nil, keyEquivalent: "")
        models.image = NSImage(systemSymbolName: "cube.transparent", accessibilityDescription: nil)
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let resident = Set(snapshot.resident.map(\.id))
        let listed = services.registrySnapshot?.listable ?? []
        if listed.isEmpty {
            submenu.addItem(disabled("No models yet"))
        }
        for model in listed {
            let row = NSMenuItem(title: model.clientID, action: #selector(toggleModel(_:)), keyEquivalent: "")
            row.target = self
            row.representedObject = model.clientID
            row.state = resident.contains(model.clientID) ? .on : .off
            row.isEnabled = model.canLoad
            if !model.canLoad { row.toolTip = model.loadBlockers.joined(separator: " ") }
            submenu.addItem(row)
        }
        submenu.addItem(.separator())
        submenu.addItem(item("Model Folders…", #selector(openModelSettings), "folder"))
        models.submenu = submenu
        menu.addItem(models)

        // The last thing that went wrong, and the last notice.
        if let error = snapshot.lastError ?? services.lastError {
            menu.addItem(.separator())
            menu.addItem(disabled(truncate(error), color: .systemRed, small: true))
        } else if let notice = snapshot.lastNotice {
            menu.addItem(.separator())
            menu.addItem(disabled(truncate(notice), small: true))
        }

        menu.addItem(.separator())
        menu.addItem(item("Copy Diagnostics", #selector(copyDiagnostics), "stethoscope"))
        menu.addItem(item("Open Logs", #selector(openLogs), "scroll"))
        menu.addItem(item("Settings…", #selector(openSettings), "gearshape", key: ","))
        menu.addItem(item("About mlx-bar", #selector(openAbout), "info.circle"))
        menu.addItem(.separator())
        menu.addItem(item("Quit mlx-bar", #selector(quit), "power", key: "q"))
        refreshIcon()
    }

    private func refreshIcon() {
        let snapshot = services.servingSnapshot
        let running = !snapshot.resident.isEmpty
        statusItem.button?.image = MenubarIcon.image(running: running)
        let waiting = services.asker.waitingCount > 0
        statusItem.button?.title = waiting ? " ?" : ""
        statusItem.button?.imagePosition = waiting ? .imageLeading : .imageOnly
        statusItem.button?.toolTip = waiting ? "A model is waiting for your answer."
            : running ? "Serving \(snapshot.resident.map { short($0.id) }.joined(separator: ", "))" : "mlx-bar"
    }

    private func item(_ title: String, _ action: Selector, _ symbol: String?, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            img.isTemplate = true
            item.image = img
        }
        return item
    }

    private func disabled(_ title: String, color: NSColor = .secondaryLabelColor, small: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: color,
            .font: NSFont.menuFont(ofSize: small ? NSFont.smallSystemFontSize : 0),
        ])
        item.isEnabled = false
        return item
    }

    private func short(_ id: String) -> String {
        let name = id.split(separator: "/").last.map(String.init) ?? id
        return name.count > 32 ? String(name.prefix(31)) + "…" : name
    }

    private func truncate(_ text: String) -> String {
        text.count > 120 ? String(text.prefix(119)) + "…" : text
    }

    // MARK: Actions

    @objc private func copyAddress() { services.copyToPasteboard(services.config.baseURL) }

    @objc private func toggleModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if services.servingSnapshot.resident.contains(where: { $0.id == id }) {
            services.unload(id)
        } else {
            services.load(id)
        }
    }

    @objc private func unloadModel(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        services.unload(id)
    }

    @objc private func copyDiagnostics() {
        Task {
            let report = await Diagnostics.report(services)
            services.copyToPasteboard(report)
        }
    }

    @objc private func openLogs() { services.openLogs() }
    @objc private func openSettings() { openSettingsWindow(.general) }
    @objc private func openModelSettings() { openSettingsWindow(.models) }

    @objc private func openAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func quit() { requestQuit() }

    @objc private func stateChanged() { refreshIcon() }

    @objc private func errorChanged() {
        guard let message = services.lastError else { return }
        services.lastError = nil
        let alert = NSAlert()
        alert.messageText = "Something went wrong"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        NSApp.activate()
        alert.runModal()
    }
}

extension MenubarController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        rebuild()
    }
}
