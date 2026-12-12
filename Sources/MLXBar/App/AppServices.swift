// SPDX-License-Identifier: Apache-2.0
//
// The one object the menu bar and the Settings window read from: config,
// and snapshots from the core (engines, registry, serving).
//
// Loosely follows oMLX's AppServices (apps/omlx-mac/Sources/AppView/
// AppServices.swift) in role: a single `@Observable` held by the
// AppDelegate. It shares no code with it.
//
// Everything shared between threads lives in MLXBarCore's actors; this
// object only mirrors their snapshots on the main thread and forwards
// clicks (plan §2, R26).

import AppKit
import MLXBarCore
import Observation
import SwiftUI

@MainActor
@Observable
final class AppServices {
    /// Models the menu can start: the registry's listable models that
    /// optiq can run. Rebuilt from every registry snapshot.
    var models: [DiscoveredModel] = []

    // MARK: Core services (M1, M2, M3)

    let engines: EngineManager
    let registry: ModelRegistry
    let downloader: Downloader
    let optiq: OptiqEngine
    let serving: ServingCore
    let asker: AppAsker

    var engineSnapshot: EngineManagerSnapshot?
    var registrySnapshot: RegistrySnapshot?
    var servingSnapshot = ServingSnapshot()
    /// Why the front door isn't running; nil while it runs.
    var frontDoorProblem: String?
    var sourceSuggestions: [SourceSuggestion] = []
    var terminalLinkStatus: TerminalLinkStatus?
    var otherEngineCopies: [EngineCopy]?
    /// "Copy into mlx-bar" in progress, by model key path.
    var copyProgress: [String: Double] = [:]

    var frontDoorTask: Task<Void, Never>?
    /// The folders oMLX may read, kept current for the serving core.
    let omlxFoldersBox: OmlxFoldersBox

    /// mlx-bar's own folder and every connected source, except the Hugging
    /// Face cache, which goes through oMLX's own switch (R25).
    nonisolated static func omlxFolders(for config: AppConfig) -> OmlxFolders {
        let plain = config.modelSources.filter { $0.kind != .huggingFaceCache }.map(\.url)
        let cache = config.modelSources.first { $0.kind == .huggingFaceCache }?.url
        return OmlxFolders(modelDirs: [AppPaths.modelsDir] + plain, hfCache: cache)
    }

    // MARK: First launch (M4)

    var appleAvailability: AppleAvailability?
    var appleContextSize: Int?
    /// The recommended download for this Mac, once the downloader knows it.
    var baselineOffer: BaselineOffer?
    /// A baseline download in progress.
    var baselineProgress: DownloadProgressLine?

    /// Mutating this saves to disk and passes the change to the core.
    var config: AppConfig {
        didSet {
            guard config != oldValue else { return }
            AppConfigStore.save(config)
            let settings = ServingSettings(config)
            Task { await serving.update(settings: settings) }
            if config.modelSources != oldValue.modelSources {
                omlxFoldersBox.value = AppServices.omlxFolders(for: config)
                let sources = config.modelSources
                Task {
                    await registry.setConnectedSources(sources)
                    await refreshSourceSuggestions()
                }
            }
            if config.port != oldValue.port || config.allowedOrigins != oldValue.allowedOrigins {
                restartFrontDoor()
            }
        }
    }

    /// Section the Settings window should show.
    var requestedSection: SettingsSection?

    /// Posted when `lastError` becomes non-nil, for the AppKit menu.
    static let errorDidChangeNotification = Notification.Name("MLXBarServicesErrorDidChange")

    var lastError: String? {
        didSet {
            guard lastError != nil, lastError != oldValue else { return }
            NotificationCenter.default.post(name: Self.errorDidChangeNotification, object: self)
        }
    }

    // MARK: Init

    init() {
        let loaded = AppConfigStore.load()
        self.config = loaded
        let registry = ModelRegistry(connectedSources: loaded.modelSources)
        self.registry = registry
        let reserve = loaded.memoryReserveGB
        self.downloader = Downloader(options: DownloaderOptions(
            budget: { SystemMemory.budget(reserveGB: reserve) },
            // A finished download is registered at once.
            onComplete: { _, _ in await registry.rescan() }
        ))
        // A fresh key every launch, held only in memory (plan §11, R2).
        let optiq = OptiqEngine(supervisor: .appDefault(), key: .generate())
        self.optiq = optiq
        let asker = AppAsker()
        self.asker = asker
        let omlx = OmlxEngine(supervisor: .appDefault(), key: .generate())
        let folders = OmlxFoldersBox(AppServices.omlxFolders(for: loaded))
        self.omlxFoldersBox = folders
        self.serving = ServingCore(
            optiq: optiq,
            settings: ServingSettings(loaded),
            spareFigure: loaded.spareFigure,
            models: { await AppServices.servable(registry) },
            asker: asker,
            apple: AppleBridge(),
            omlx: omlx,
            omlxFolders: { folders.value }
        )
        // Repairs and updates drain the running engine first (plan §3).
        let downloader = self.downloader
        self.engines = EngineManager(runtime: ServingRuntimeControl(core: serving, downloadsRunning: {
            await downloader.snapshots().contains { $0.isActive }
        }))
        asker.onDontAskAgain = { [weak self] in self?.config.askBeforeLoading = false }
    }

    /// What the serving core may load: the registry's listable models.
    nonisolated static func servable(_ registry: ModelRegistry) async -> [ServableModel] {
        // oMLX knows a model by its folder name only. The first model with a
        // name keeps it; a second with the same name (ignoring case) can't
        // run on oMLX in place, and is offered "Copy into mlx-bar" (plan §7).
        // Models in a Hugging Face cache aren't named by folder there.
        // Collisions are counted over every model in every folder oMLX reads,
        // not only the ones that can load: a blocked model (unallowed code,
        // R3) sharing a folder name must never be what oMLX loads under it.
        // The core also checks oMLX's own path for the name before loading.
        // Nothing is served from last run's cache: a folder may have changed
        // while mlx-bar was off (R3, consultation 7).
        guard await registry.scannedSinceStart else { return [] }
        let snapshot = await registry.snapshot
        var counts: [String: Int] = [:]
        for m in snapshot.models where m.primaryLocation.sourceKind != .huggingFaceCache {
            // One count per model: the same files reached by two paths are
            // one model, not a collision with itself.
            for name in Set(m.locations.map { URL(fileURLWithPath: $0.modelRoot).lastPathComponent.lowercased() }) {
                counts[name, default: 0] += 1
            }
        }
        var taken = Set<String>()
        return snapshot.listable.compactMap { m in
            guard let facts = m.facts else { return nil }
            var omlxID: String? = nil
            if m.primaryLocation.sourceKind != .huggingFaceCache {
                let name = URL(fileURLWithPath: m.primaryLocation.modelRoot).lastPathComponent
                // Only a name that belongs to exactly one folder runs in place.
                if counts[name.lowercased(), default: 0] == 1, taken.insert(name.lowercased()).inserted { omlxID = name }
            }
            // OptiQ models on optiq; embeddings on oMLX; plain MLX chat on
            // oMLX once it runs (the registry's best-engine rule). A model in
            // a Hugging Face cache, which oMLX can't run in place, stays on
            // optiq when optiq can run it, as before oMLX was installed
            // (consultation 7).
            var engine = m.binding.defaultEngine
            if engine == .omlx, m.primaryLocation.sourceKind == .huggingFaceCache, m.binding.available.contains(.optiq) {
                engine = .optiq
            }
            return ServableModel(
                id: m.clientID, facts: facts, sizeBytes: m.sizeBytes, vision: m.classification.vision,
                canLoad: m.canLoad, loadBlockers: m.loadBlockers,
                engine: engine, created: nil,
                category: m.category, omlxID: omlxID, codeFingerprint: m.code?.fingerprint
            )
        }
    }

    func model(withID id: String) -> DiscoveredModel? {
        models.first { $0.id == id }
    }

    // MARK: Startup

    /// Runs once: clean up what a crashed launch left, then start the core.
    func bootstrap() {
        // A helper that died leaves its process group behind; stop it before
        // anything else can start (plan §5).
        let swept = SupervisorSweep.sweep()
        NSLog("mlx-bar: launch sweep — \(swept)")
        BackupExclusion.applyDefaults()
        startCoreServices()
        startServing()
        prepareBaselineOffer()
        followDownloads()
        resumeDownloads()
    }

    /// Runs once, after the registry's first snapshot (plan §12, S3).
    func autoStartIfWanted() {
        // Each still goes through the gate, so it asks if memory is short.
        for id in config.loadAtLaunch { load(id) }
    }

    // MARK: Serving (M3)

    private func startServing() {
        Task { [weak self] in
            guard let self else { return }
            for await snapshot in await serving.updates() { servingSnapshot = snapshot }
        }
        PressureWatcher.shared.start { [weak self] level in
            guard let self else { return }
            Task { await self.serving.pressureChanged(to: level) }
        }
        restartFrontDoor()
    }

    func restartFrontDoor() {
        frontDoorTask?.cancel()
        let door = FrontDoor(core: serving, port: config.port, allowedOrigins: config.allowedOrigins)
        let port = config.port
        frontDoorProblem = nil
        frontDoorTask = Task { [weak self] in
            do {
                try await door.run()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                // Name who holds the port (R12); never stop it unasked.
                let conflict = PortConflictResolver(host: AppConfig.host, port: port).describeConflict()
                var message = String(describing: error)
                if let pid = conflict.pid {
                    message += " It's held by \(conflict.ownerName ?? "a process") (pid \(pid))."
                }
                message += " Change the port in Settings → General, or quit that app."
                self?.frontDoorProblem = message
                self?.lastError = message
            }
        }
    }

    func load(_ id: String) {
        Task { await serving.load(id) }
    }

    func unload(_ id: String) {
        Task { await serving.unload(id) }
    }

    /// Engines always stop when mlx-bar quits.
    func stopEverything() async {
        frontDoorTask?.cancel()
        // Leaves any download resumable; the next launch picks it up.
        await downloader.stopAll()
        await serving.stopEverything()
    }

    // MARK: Overrides

    func override(for id: String) -> ModelOverride {
        config.override(for: id)
    }

    func setOverride(_ override: ModelOverride, for id: String) {
        var next = config
        if override.isEmpty {
            next.modelOverrides.removeValue(forKey: id)
        } else {
            next.modelOverrides[id] = override
        }
        config = next
    }

    // MARK: Shell helpers

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openLogs() {
        try? FileManager.default.createDirectory(at: AppPaths.logsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(AppPaths.logsDir)
    }

    func copyToPasteboard(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }
}

/// The current oMLX folders, readable from the serving core's actor.
final class OmlxFoldersBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: OmlxFolders
    init(_ value: OmlxFolders) { current = value }
    var value: OmlxFolders {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }
}
