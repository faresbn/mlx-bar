// SPDX-License-Identifier: Apache-2.0
//
// The Settings window: plain native SwiftUI, four sections. M0 gives them
// their places; each milestone fills its own (Engines in M1, Models in M2,
// Memory in M3, General as features land).

import MLXBarCore
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable, Sendable {
    case general, engines, models, memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .engines: "Engines"
        case .models:  "Models"
        case .memory:  "Memory"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .engines: "shippingbox"
        case .models:  "cube"
        case .memory:  "memorychip"
        }
    }
}

struct SettingsView: View {
    @Environment(AppServices.self) private var services
    @State private var selection: SettingsSection = .general

    var body: some View {
        TabView(selection: $selection) {
            ForEach(SettingsSection.allCases) { section in
                Tab(section.title, systemImage: section.symbol, value: section) {
                    pane(for: section)
                }
            }
        }
        .frame(width: 560, height: 420)
        .onChange(of: services.requestedSection, initial: true) { _, requested in
            guard let requested else { return }
            selection = requested
            services.requestedSection = nil
        }
    }

    @ViewBuilder
    private func pane(for section: SettingsSection) -> some View {
        switch section {
        case .general: GeneralPane()
        case .engines: EnginesPane()
        case .models:  ModelsPane()
        case .memory:  PlaceholderPane(text: "Memory settings will appear here.")
        }
    }
}

private struct GeneralPane: View {
    @Environment(AppServices.self) private var services
    @State private var dataSize: Int64?
    @State private var confirmRemoval = false
    @State private var backUpModels = false

    var body: some View {
        Form {
            LabeledContent("Address for apps") {
                HStack {
                    Text(services.config.baseURL).textSelection(.enabled).monospaced().fixedSize()
                    Button("Copy") { services.copyToPasteboard(services.config.baseURL) }
                }
            }
            Section("Data") {
                LabeledContent("Data folder") {
                    HStack {
                        Text(AppPaths.abbreviateTilde(AppPaths.baseDir.path)).textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle)
                        Button("Reveal") { services.revealInFinder(AppPaths.baseDir) }
                    }
                }
                LabeledContent("Size", value: dataSize.map(MemoryUnits.label) ?? "…")
                Toggle("Back up downloaded models", isOn: $backUpModels)
                    .onChange(of: backUpModels) { _, value in services.modelsBackedUp = value }
                Button("Move All mlx-bar Data to the Trash…", role: .destructive) { confirmRemoval = true }
            }
        }
        .formStyle(.grouped)
        .task {
            backUpModels = services.modelsBackedUp
            dataSize = await services.dataFolderSummary().bytes
        }
        .confirmationDialog("Move all of mlx-bar's data to the Trash?", isPresented: $confirmRemoval) {
            Button("Move to Trash and Quit", role: .destructive) { services.moveAllDataToTrashAndQuit() }
        } message: {
            Text("This stops every engine and moves \(AppPaths.abbreviateTilde(AppPaths.baseDir.path)) (\(dataSize.map(MemoryUnits.label) ?? "its contents")) to the Trash: engines, downloaded models and settings. Models in folders you connected aren't touched. mlx-bar then quits.")
        }
    }
}

private struct PlaceholderPane: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
