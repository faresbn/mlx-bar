// SPDX-License-Identifier: Apache-2.0
//
// Settings → Models (plan §4): the folders mlx-bar reads, the models it
// found, and the empty, broken or unclear copies it flags. Nothing is moved
// to the Trash without a confirmation naming the folder and its size.

import AppKit
import MLXBarCore
import SwiftUI

struct ModelsPane: View {
    @Environment(AppServices.self) private var services
    @State private var toTrash: RegistryModel?
    @State private var confirmEmpty = false

    private var snapshot: RegistrySnapshot? { services.registrySnapshot }

    var body: some View {
        Form {
            Section("Folders") {
                ForEach(snapshot?.sources ?? []) { source in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(source.kind.displayName)
                            Text(source.displayPath).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(sourceStatus(source)).font(.caption).foregroundStyle(.secondary)
                        if source.kind != .mlxBar {
                            Button("Disconnect") { services.disconnect(path: source.path) }
                        }
                    }
                }
                ForEach(services.sourceSuggestions) { suggestion in
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(suggestion.kind.displayName): \(suggestion.modelCount) model\(suggestion.modelCount == 1 ? "" : "s")")
                            Text(suggestion.displayPath).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Connect") { services.connect(suggestion) }
                    }
                }
                Button("Add a Folder…") { addFolder() }
            }

            Section {
                if services.hasRecommendedEmbedding {
                    Text("\(RecommendedEmbedding.displayName) is here. In AnythingLLM, choose the Generic OpenAI embedder, use \(services.config.openAIBaseURL), and paste its id below.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack {
                        Text("AnythingLLM needs an embedding model to read your documents.")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Get \(RecommendedEmbedding.displayName) (\(MemoryUnits.label(RecommendedEmbedding.downloadBytes)))") {
                            services.getRecommendedEmbedding()
                        }
                    }
                }
                if let progress = services.baselineProgress {
                    ProgressView(value: progress.fraction) { Text(progress.label).font(.caption) }
                }
                Toggle("List embedding models to clients", isOn: Binding(
                    get: { services.config.listEmbeddingModels },
                    set: { services.config.listEmbeddingModels = $0 }
                ))
                .help("Off by default: AnythingLLM's chat list would offer them for chat. Its embedder takes the id you paste.")
            } header: {
                Text("Embeddings")
            }

            Section("Models") {
                if let snapshot, snapshot.models.allSatisfy({ $0.health.isFlagged }) {
                    Text(snapshot.emptyState == .noSourcesConnected
                         ? "No models yet. Connect a folder above, or download one."
                         : "No usable models in the connected folders.")
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshot?.models.filter { !$0.health.isFlagged } ?? []) { model in
                    ModelRow(model: model, toTrash: $toTrash)
                }
            }

            if let flagged = snapshot?.flagged, !flagged.isEmpty {
                Section {
                    ForEach(flagged) { model in
                        ModelRow(model: model, toTrash: $toTrash)
                    }
                    if snapshot?.offersRemoveAllEmptyFolders == true {
                        Button("Remove All Empty Folders…") { confirmEmpty = true }
                    }
                } header: {
                    Text("Needs attention")
                }
            }
        }
        .formStyle(.grouped)
        .task { await services.refreshSourceSuggestions() }
        .confirmationDialog(
            "Move this folder to the Trash?",
            isPresented: Binding(get: { toTrash != nil }, set: { if !$0 { toTrash = nil } }),
            presenting: toTrash
        ) { model in
            Button("Move to Trash", role: .destructive) { services.moveToTrash(model) }
        } message: { model in
            Text("\(model.displayPath)\n\(model.sizeLabel)")
        }
        .confirmationDialog("Move every empty model folder to the Trash?", isPresented: $confirmEmpty) {
            Button("Move to Trash", role: .destructive) { services.removeAllEmptyFolders() }
        } message: {
            Text((snapshot?.emptyFolders ?? []).map(\.displayPath).joined(separator: "\n"))
        }
    }

    private func sourceStatus(_ source: SourceState) -> String {
        switch source.status {
        case .missing: return "Missing"
        case .unreadable: return "Can't read"
        default:
            if source.isScanning { return "Scanning…" }
            return "\(source.modelCount) model\(source.modelCount == 1 ? "" : "s")"
                + (source.flaggedCount > 0 ? ", \(source.flaggedCount) flagged" : "")
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Connect"
        if panel.runModal() == .OK, let url = panel.url { services.connectFolder(url) }
    }
}

private struct ModelRow: View {
    @Environment(AppServices.self) private var services
    let model: RegistryModel
    @Binding var toTrash: RegistryModel?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(model.clientID).textSelection(.enabled)
                if model.category == .embedding {
                    Button("Copy ID") { services.copyToPasteboard(model.clientID) }.controlSize(.small)
                }
                Spacer()
                Text(model.sizeLabel).foregroundStyle(.secondary)
            }
            Text(details).font(.caption).foregroundStyle(.secondary)
            if model.health.isFlagged {
                Text("\(model.health.label): \(model.health.explanation)").font(.caption).foregroundStyle(.orange)
                Button("Move to Trash…") { toTrash = model }
            }
            if model.canLoad {
                // Off by default; it still goes through the gate (plan §12, S3).
                Toggle("Load when mlx-bar opens", isOn: Binding(
                    get: { services.config.loadAtLaunch.contains(model.clientID) },
                    set: { on in
                        services.config.loadAtLaunch.removeAll { $0 == model.clientID }
                        if on { services.config.loadAtLaunch.append(model.clientID) }
                    }
                )).font(.caption)
            }
            if let copy = model.looksLikeCopyOf {
                Text("Looks like a copy of \(copy)").font(.caption).foregroundStyle(.secondary)
            }
            if let code = model.code {
                Toggle(isOn: Binding(get: { model.codeAllowed }, set: { services.setCodeAllowed($0, for: model) })) {
                    Text("\(code.summary). Allow it to run when this model loads").font(.caption)
                }
            }
            if model.primaryLocation.sourceID.path != AppPaths.modelsDir.path, model.health == .ready {
                if let progress = services.copyProgress[model.key.path] {
                    ProgressView(value: progress) { Text("Copying into mlx-bar").font(.caption) }
                } else {
                    Button("Copy into mlx-bar") { services.copyIntoMLXBar(model) }.controlSize(.small)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var details: String {
        var parts = [model.category.displayName + (model.classification.vision ? " with vision" : "")]
        if model.classification.confidence == .guess { parts.append("a guess") }
        if let engine = model.binding.defaultEngine { parts.append("runs on \(engine.displayName)") }
        else if let first = model.binding.capable.first { parts.append("needs \(first.displayName)") }
        if !model.isAvailable { parts.append("unavailable") }
        return parts.joined(separator: " · ")
    }
}
