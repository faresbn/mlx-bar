// SPDX-License-Identifier: Apache-2.0
//
// The app's side of the engine manager (M1) and the model registry (M2):
// it follows their snapshots and turns Settings clicks into their actions.
// Every failure lands in `lastError`, which the menu and Settings show.

import AppKit
import MLXBarCore

extension AppServices {
    func startCoreServices() {
        Task { [weak self] in
            guard let self else { return }
            for await snapshot in await engines.updates() {
                engineSnapshot = snapshot
                // Plain MLX chat models move to oMLX once it's installed
                // (plan §4's best-engine rule).
                var serving: Set<EngineID> = []
                if snapshot.engine(.optiq)?.installedVersion != nil { serving.insert(.optiq) }
                if snapshot.engine(.omlx)?.installedVersion != nil { serving.insert(.omlx) }
                await registry.setServingEngines(serving.isEmpty ? [.optiq] : serving)
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await engines.resumeInterrupted()
            await engines.refreshSizes()
        }
        Task { [weak self] in
            guard let self else { return }
            await registry.start()
            await refreshSourceSuggestions()
            var first = true
            for await snapshot in await registry.updates() {
                registrySnapshot = snapshot
                models = snapshot.listable
                    .filter { $0.canLoad && $0.binding.available.contains(.optiq) }
                    .compactMap(\.facts)
                if first {
                    first = false
                    autoStartIfWanted()
                }
            }
        }
    }

    // MARK: Engines

    private func perform(_ what: String, _ action: @escaping () async throws -> Void) {
        Task { [weak self] in
            do { try await action() } catch { self?.lastError = "\(what) failed: \(error)" }
        }
    }

    func installAllEngines() { perform("Installing the engines") { [engines] in try await engines.installAll() } }
    func install(_ e: EngineID) { perform("Installing \(e.displayName)") { [engines] in try await engines.install(e) } }
    func repair(_ e: EngineID) { perform("Repairing \(e.displayName)") { [engines] in try await engines.repair(e) } }
    func rollBack(_ e: EngineID) { perform("Rolling back \(e.displayName)") { [engines] in try await engines.rollBack(e) } }
    func requestCommandLineTools() { Task { await engines.requestCommandLineTools() } }

    func refreshTerminalLinks() {
        Task { terminalLinkStatus = await TerminalLinks().status() }
    }

    func makeTerminalLinks() {
        perform("Making optiq and omlx available in Terminal") { [weak self] in
            let status = try await TerminalLinks().makeAvailable()
            await MainActor.run { self?.terminalLinkStatus = status }
        }
    }

    func removeTerminalLinks() {
        Task { terminalLinkStatus = await TerminalLinks().remove() }
    }

    func findOtherEngineCopies() {
        Task.detached { [weak self] in
            let found = EngineCopyFinder().find()
            await MainActor.run { self?.otherEngineCopies = found }
        }
    }

    func trashOtherCopy(_ copy: EngineCopy) {
        do {
            try EngineCopyFinder().moveToTrash(copy)
            otherEngineCopies?.removeAll { $0.id == copy.id }
        } catch {
            lastError = "Couldn't move \(copy.path.path) to the Trash: \(error)"
        }
    }

    // MARK: Model sources

    func refreshSourceSuggestions() async {
        sourceSuggestions = await registry.suggestedSources()
    }

    func connect(_ suggestion: SourceSuggestion) {
        guard !config.modelSources.contains(suggestion.modelSource) else { return }
        config.modelSources.append(suggestion.modelSource)
    }

    func connectFolder(_ url: URL) {
        let source = ModelSource(path: AppPaths.abbreviateTilde(url.path), kind: .folder)
        guard !config.modelSources.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) else { return }
        config.modelSources.append(source)
    }

    func disconnect(path: String) {
        config.modelSources.removeAll { $0.url.standardizedFileURL.path == URL(fileURLWithPath: path).standardizedFileURL.path }
    }

    // MARK: Models

    func moveToTrash(_ model: RegistryModel, locationPath: String? = nil) {
        Task { [weak self] in
            guard let self else { return }
            do { _ = try await registry.moveToTrash(model.key, locationPath: locationPath) }
            catch { lastError = "Didn't move \(model.name) to the Trash: \(error)" }
        }
    }

    func removeAllEmptyFolders() {
        Task { [weak self] in
            guard let self else { return }
            let result = await registry.removeAllEmptyFolders()
            if !result.skipped.isEmpty {
                lastError = "Left \(result.skipped.count) folder(s) alone because they changed since the scan."
            }
        }
    }

    func setCodeAllowed(_ allowed: Bool, for model: RegistryModel) {
        Task { await registry.setCodeAllowed(allowed, for: model.key) }
    }

    func setCategory(_ category: ModelCategory?, for model: RegistryModel) {
        Task { await registry.setCategory(category, for: model.key) }
    }

    func copyIntoMLXBar(_ model: RegistryModel) {
        let key = model.key.path
        copyProgress[key] = 0
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await registry.copyIntoMLXBar(model.key) { progress in
                    Task { @MainActor [weak self] in self?.copyProgress[key] = progress.fraction }
                }
            } catch {
                lastError = "Couldn't copy \(model.name) into mlx-bar: \(error)"
            }
            copyProgress[key] = nil
        }
    }

    // MARK: Data folder

    var modelsBackedUp: Bool {
        get { BackupExclusion.modelsAreBackedUp() }
        set { BackupExclusion.setModelsBackedUp(newValue) }
    }

    func dataFolderSummary() async -> DataFolderSummary {
        await DataRemoval().summary()
    }

    /// Stops every engine and download, removes the login item and the
    /// Terminal links, moves the data folder to the Trash, then quits:
    /// running on would only recreate the folder (plan §3, S6).
    func moveAllDataToTrashAndQuit() {
        // The front door and downloads stop first, so nothing starts again
        // while the engines stop (consultation 7); the removal's own sweep
        // then stops anything left.
        let removal = DataRemoval(stopEngines: { [weak self] in
            await self?.stopEverything()
        })
        Task { [weak self] in
            do {
                _ = try await removal.moveAllToTrash()
                NSApp.terminate(nil)
            } catch {
                self?.lastError = "Couldn't move mlx-bar's data to the Trash: \(error)"
            }
        }
    }
}
