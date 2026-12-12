// SPDX-License-Identifier: Apache-2.0
//
// Settings → Engines (plan §3): each engine's version, status and folder
// size, with Install, Repair, Roll back and "Make available in Terminal",
// plus other copies of optiq or oMLX found on the Mac.

import MLXBarCore
import SwiftUI

struct EnginesPane: View {
    @Environment(AppServices.self) private var services
    @State private var copyToTrash: EngineCopy?

    var body: some View {
        Form {
            Section {
                ForEach(services.engineSnapshot?.engines ?? []) { engine in
                    EngineRow(engine: engine)
                }
                if let snapshot = services.engineSnapshot,
                   snapshot.engines.contains(where: \.canInstall), !snapshot.isBusy {
                    Button("Install Both Engines") { services.installAllEngines() }
                }
            } header: {
                Text("Engines")
            } footer: {
                Text("mlx-bar installs its own optiq and oMLX in its data folder. They're kept out of Time Machine, since they reinstall from mlx-bar's lock files.")
            }

            Section("Terminal") {
                terminalRow
            }

            Section {
                otherCopies
            } header: {
                Text("Other copies on this Mac")
            } footer: {
                Text("mlx-bar keeps one copy of each engine. Copies installed by Homebrew or pip are never moved; mlx-bar shows the command that removes them instead.")
            }
        }
        .formStyle(.grouped)
        .onAppear {
            services.refreshTerminalLinks()
            if services.otherEngineCopies == nil { services.findOtherEngineCopies() }
        }
        .confirmationDialog(
            "Move this copy to the Trash?",
            isPresented: Binding(get: { copyToTrash != nil }, set: { if !$0 { copyToTrash = nil } }),
            presenting: copyToTrash
        ) { copy in
            Button("Move to Trash", role: .destructive) { services.trashOtherCopy(copy) }
        } message: { copy in
            Text("\(copy.path.path)\n\(MemoryUnits.label(copy.sizeBytes))")
        }
    }

    @ViewBuilder private var terminalRow: some View {
        if let status = services.terminalLinkStatus {
            let linked = !status.linked.isEmpty
            LabeledContent("optiq and omlx in Terminal") {
                Button(linked ? "Remove" : "Make Available") {
                    linked ? services.removeTerminalLinks() : services.makeTerminalLinks()
                }
            }
            if linked {
                Text("Linked in \(AppPaths.abbreviateTilde(status.binDir.path)): \(status.linked.map(\.displayName).joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(status.conflicts.sorted(by: { $0.key.rawValue < $1.key.rawValue }), id: \.key) { engine, note in
                Text("\(engine.displayName): \(note)").font(.caption).foregroundStyle(.orange)
            }
            if status.binDirOnPATH == false {
                Text("\(AppPaths.abbreviateTilde(status.binDir.path)) isn't on your PATH. Add this line to your shell profile:")
                    .font(.caption).foregroundStyle(.secondary)
                Text(status.pathLine).font(.caption.monospaced()).textSelection(.enabled)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private var otherCopies: some View {
        switch services.otherEngineCopies {
        case nil:
            ProgressView().controlSize(.small)
        case let copies? where copies.isEmpty:
            Text("None found.").foregroundStyle(.secondary)
        case let copies?:
            ForEach(copies) { copy in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(copy.summary)
                        Spacer()
                        Text(MemoryUnits.label(copy.sizeBytes)).foregroundStyle(.secondary)
                    }
                    switch copy.removal {
                    case .moveToTrash:
                        Button("Move to Trash…") { copyToTrash = copy }
                    case .command(let command):
                        Text(command).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

private struct EngineRow: View {
    @Environment(AppServices.self) private var services
    let engine: EngineSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(engine.displayName).font(.headline)
                if let version = engine.installedVersion { Text(version).foregroundStyle(.secondary) }
                Spacer()
                if let bytes = engine.folderBytes { Text(MemoryUnits.label(bytes)).foregroundStyle(.secondary) }
            }
            Text(statusText).font(.callout).foregroundStyle(statusColor)
            if let progress = engine.progress, engine.isBusy {
                if let fraction = progress.fraction {
                    ProgressView(value: fraction) { Text(progress.step.title) }
                } else {
                    ProgressView { Text(progress.step.title) }
                }
                if !progress.detail.isEmpty {
                    Text(progress.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let error = engine.lastError {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if engine.canInstall { Button("Install") { services.install(engine.id) } }
                if engine.canRepair { Button("Repair") { services.repair(engine.id) } }
                if engine.canRollBack { Button("Roll Back") { services.rollBack(engine.id) } }
                if case .needsCommandLineTools = engine.status {
                    Button("Install Apple's Command Line Tools") { services.requestCommandLineTools() }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var statusText: String {
        switch engine.status {
        case .notInstalled: "Not installed"
        case .installed: "Installed and checked"
        case .broken(let why): "Needs repair: \(why)"
        case .working(let op): "\(op.title)…"
        case .interrupted: "An install was cut off; mlx-bar finishes it."
        case .needsCommandLineTools(let package): "\(package) has to be built here, which needs Apple's Command Line Tools."
        }
    }

    private var statusColor: Color {
        switch engine.status {
        case .installed: .green
        case .broken, .needsCommandLineTools: .orange
        default: .secondary
        }
    }
}
