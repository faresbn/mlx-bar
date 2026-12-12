// SPDX-License-Identifier: Apache-2.0
//
// The registry: every model mlx-bar knows, once, with what it is, whether
// it's usable, and which engine runs it best (plan §4, M2).
//
// One actor owns the state; everyone else reads Sendable snapshots.
// - At launch it publishes the last saved scan straight away, so the menu is
//   ready without rescanning, then rescans in the background (O6).
// - Scanning runs off the actor, in a detached task, so reading a snapshot
//   never waits for disk.
// - A source folder changing (FSEvents) rescans that source. A source that
//   disappears shows as missing with its models unavailable, and comes back
//   by itself when the folder returns (S4).
// - Connecting a source is the user's call: the app appends the accepted
//   suggestion to `AppConfig.modelSources`, saves config, and passes the list
//   to `setConnectedSources`. The registry never writes config.json.

import Foundation

public struct RegistryConfiguration: Sendable {
    /// Where `registry.json` and `model-choices.json` live.
    public var dataDir: URL
    /// mlx-bar's own models folder, always a source.
    public var modelsDir: URL
    public var home: URL
    /// For `HF_HUB_CACHE` and `HF_HOME`.
    public var environment: [String: String]
    /// FSEvents and the missing-source check. Off in most tests.
    public var watchForChanges: Bool
    /// How often missing sources are looked for again.
    public var missingSourceCheckInterval: Duration
    public var incompleteWindow: TimeInterval
    public var trasher: RegistryTrasher
    public var freeSpace: RegistryFreeSpace
    public var now: @Sendable () -> Date

    public init(
        dataDir: URL = AppPaths.baseDir,
        modelsDir: URL = AppPaths.modelsDir,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        watchForChanges: Bool = true,
        missingSourceCheckInterval: Duration = .seconds(20),
        incompleteWindow: TimeInterval = RegistryTuning.incompleteWindow,
        trasher: @escaping RegistryTrasher = ModelTrash.systemTrash,
        freeSpace: @escaping RegistryFreeSpace = ModelCopier.systemFreeSpace,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.dataDir = dataDir
        self.modelsDir = modelsDir
        self.home = home
        self.environment = environment
        self.watchForChanges = watchForChanges
        self.missingSourceCheckInterval = missingSourceCheckInterval
        self.incompleteWindow = incompleteWindow
        self.trasher = trasher
        self.freeSpace = freeSpace
        self.now = now
    }
}

public actor ModelRegistry {
    private let configuration: RegistryConfiguration
    private var connected: [ModelSource]
    private var scans: [SourceID: SourceScan] = [:]
    private var choices: RegistryChoices
    /// Engines that can serve now. optiq until M1/M5 say otherwise.
    private var serving: Set<EngineID> = [.optiq]
    private var scanning: Set<SourceID> = []
    private var pending: Set<SourceID> = []
    private var current: RegistrySnapshot = .initial
    private var continuations: [UUID: AsyncStream<RegistrySnapshot>.Continuation] = [:]
    private var watcher: SourceWatcher?
    private var watchedPaths: [String] = []
    private var pollTask: Task<Void, Never>?

    /// Reads the saved registry and choices, and publishes them at once.
    public init(configuration: RegistryConfiguration = RegistryConfiguration(), connectedSources: [ModelSource] = []) {
        self.configuration = configuration
        self.connected = connectedSources
        self.choices = RegistryStore.loadChoices(dataDir: configuration.dataDir)
        let cache = RegistryStore.loadCache(dataDir: configuration.dataDir)
        var scans: [SourceID: SourceScan] = [:]
        for scan in cache.scans { scans[scan.id] = scan }
        self.scans = scans
        self.current = Self.makeSnapshot(
            sources: Self.ordered(configuration: configuration, connected: connectedSources),
            scans: scans, scanning: [], choices: choices, serving: [.optiq], now: configuration.now()
        )
    }

    // MARK: - Reading

    public var snapshot: RegistrySnapshot { current }

    /// The current snapshot, then every new one.
    public func updates() -> AsyncStream<RegistrySnapshot> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RegistrySnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuations[id] = continuation
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeContinuation(id) }
        }
        return stream
    }

    private func removeContinuation(_ id: UUID) { continuations[id] = nil }

    /// Sources that exist on this Mac, hold at least one model, and aren't
    /// connected yet. Nothing is connected until the user accepts one.
    public func suggestedSources() async -> [SourceSuggestion] {
        let taken = Set(Self.ordered(configuration: configuration, connected: connected)
            .map { RegistryFiles.realPath($0.id.path) ?? $0.id.path })
        let candidates = SourceLocator.candidates(home: configuration.home, environment: configuration.environment)
        let options = scanOptions
        return await Task.detached(priority: .utility) {
            candidates.compactMap { c -> SourceSuggestion? in
                guard RegistryFiles.isDirectory(c.path),
                      !taken.contains(RegistryFiles.realPath(c.path) ?? c.path) else { return nil }
                let count = SourceScanner.modelCount(at: c.path, kind: c.kind, options: options)
                return count > 0 ? SourceSuggestion(kind: c.kind, path: c.path, modelCount: count) : nil
            }
        }.value
    }

    // MARK: - Lifecycle

    /// Starts watching and rescans every source.
    public func start() async {
        if configuration.watchForChanges { startWatching() }
        await rescan()
        scannedSinceStart = true
    }

    /// False until `start()`'s first full rescan has finished. Until then the
    /// snapshot is the cache from the last run, which can't authorize running
    /// a model's code (R3, consultation 7).
    public private(set) var scannedSinceStart = false

    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        watcher?.stop()
        watcher = nil
        for c in continuations.values { c.finish() }
        continuations.removeAll()
    }

    /// The connected sources, from `AppConfig.modelSources`. New ones are
    /// scanned; removed ones are forgotten.
    public func setConnectedSources(_ sources: [ModelSource]) async {
        let before = Set(orderedSources.map(\.id))
        connected = sources
        let after = orderedSources.map(\.id)
        for id in scans.keys where !after.contains(id) { scans[id] = nil }
        saveCache()
        publish()
        rewatch()
        await rescan(after.filter { !before.contains($0) })
    }

    /// Engines that can serve now, so bindings follow what's installed and
    /// running: oMLX joins in M5.
    public func setServingEngines(_ engines: Set<EngineID>) {
        guard engines != serving else { return }
        serving = engines
        publish()
    }

    /// Rescans the given sources, or all of them.
    public func rescan(_ ids: [SourceID]? = nil) async {
        let all = orderedSources
        let wanted = ids.map { list in all.filter { list.contains($0.id) } } ?? all
        guard !wanted.isEmpty else { return }

        var jobs: [(SourceID, SourceKind, SourceScan?)] = []
        for source in wanted {
            if scanning.contains(source.id) { pending.insert(source.id); continue }
            jobs.append((source.id, source.kind, scans[source.id]))
        }
        guard !jobs.isEmpty else { return }
        scanning.formUnion(jobs.map(\.0))
        publish()

        let options = scanOptions
        let sendableJobs = jobs
        let results = await Task.detached(priority: .utility) {
            sendableJobs.map { SourceScanner.scan($0.0, kind: $0.1, previous: $0.2, options: options) }
        }.value

        let stillConnected = Set(orderedSources.map(\.id))
        for result in results where stillConnected.contains(result.id) { scans[result.id] = result }
        scanning.subtract(jobs.map(\.0))
        saveCache()
        publish()
        rewatch()

        let again = pending.intersection(jobs.map(\.0))
        pending.subtract(again)
        if !again.isEmpty { await rescan(Array(again)) }
    }

    /// Looks again at every source whose presence changed: a missing one that
    /// came back, or one that went away. The slow timer calls this; FSEvents
    /// can't watch a folder that isn't there.
    public func checkSources() async {
        let changed = orderedSources.filter { source in
            let exists = RegistryFiles.isDirectory(source.id.path)
            let status = scans[source.id]?.status ?? .unknown
            return exists != (status == .available)
        }.map(\.id)
        if !changed.isEmpty { await rescan(changed) }
    }

    // MARK: - Your choices

    /// Corrects a model's category; nil goes back to mlx-bar's own read.
    /// Saved, and kept for as long as the model's folder is where it is.
    public func setCategory(_ category: ModelCategory?, for key: ModelKey) {
        choices.categoryCorrections[key.path] = category
        RegistryStore.saveChoices(choices, dataDir: configuration.dataDir)
        publish()
    }

    /// Allows (or stops allowing) a model that contains code to load (R3).
    /// The allowance is for the code as it is now: if its files change, it
    /// lapses and the model is blocked again.
    public func setCodeAllowed(_ allowed: Bool, for key: ModelKey) {
        guard let code = current.model(key)?.code else { return }
        choices.codeAllowances[key.path] = allowed ? code.fingerprint : nil
        RegistryStore.saveChoices(choices, dataDir: configuration.dataDir)
        publish()
    }

    // MARK: - Removing

    /// Moves one location of a model to the Trash after re-checking it (R6).
    /// `locationPath` defaults to the primary location. The UI confirms
    /// first, naming the folder and its size.
    public func moveToTrash(_ key: ModelKey, locationPath: String? = nil) async throws(ModelTrashRefusal) -> ModelTrashOutcome {
        guard let model = current.model(key) else { throw .unknownModel }
        let location: ModelLocation
        if let locationPath {
            guard let found = model.locations.first(where: { $0.path == locationPath }) else {
                throw .unknownLocation(locationPath)
            }
            location = found
        } else {
            location = model.primaryLocation
        }
        let outcome = try trash(location)
        await rescan([location.sourceID])
        return outcome
    }

    /// "Remove all empty folders": every folder flagged Empty goes to the
    /// Trash, each re-checked first. A folder that has gained files since is
    /// left alone.
    public func removeAllEmptyFolders() async -> RegistryEmptyFolderCleanup {
        var trashed: [ModelTrashOutcome] = []
        var skipped: [String: String] = [:]
        var touched = Set<SourceID>()
        for model in current.emptyFolders {
            for location in model.locations {
                do {
                    trashed.append(try trash(location))
                    touched.insert(location.sourceID)
                } catch {
                    skipped[location.path] = error.description
                }
            }
        }
        if !touched.isEmpty { await rescan(Array(touched)) }
        return RegistryEmptyFolderCleanup(trashed: trashed, skipped: skipped)
    }

    private func trash(_ location: ModelLocation) throws(ModelTrashRefusal) -> ModelTrashOutcome {
        guard let folder = scans[location.sourceID]?.folders.first(where: { $0.location.path == location.path }) else {
            throw .unknownLocation(location.path)
        }
        let roots = orderedSources.filter { scans[$0.id]?.status == .available }.map(\.id.path)
        let options = scanOptions
        let entry = SourceScanner.Entry(path: location.path, layout: location.layout, publisher: folder.publisher, name: folder.name)
        let checked = ModelTrash.check(
            location: location,
            recordedRealPath: folder.locationRealPath,
            connectedRoots: roots,
            expectedHealth: folder.inspection.health,
            expectedSize: folder.inspection.sizeBytes,
            reinspect: { _ in
                let fresh = SourceScanner.inspect(entry, sourceID: location.sourceID, kind: location.sourceKind, reuse: nil, options: options)
                return (fresh.inspection.health, fresh.inspection.sizeBytes)
            }
        )
        switch checked {
        case .failure(let refusal): throw refusal
        case .success(let url):
            switch ModelTrash.move(url, trasher: configuration.trasher) {
            case .failure(let refusal): throw refusal
            case .success(let outcome): return outcome
            }
        }
    }

    // MARK: - Copying

    /// "Copy into mlx-bar": copies a ready model from a connected source into
    /// mlx-bar's folder with progress, verifies it, and registers it. Returns
    /// the new entry. Cancelling the calling task cancels the copy, and
    /// nothing is left behind.
    public func copyIntoMLXBar(
        _ key: ModelKey,
        progress: @escaping @Sendable (ModelCopyProgress) -> Void = { _ in }
    ) async throws(ModelCopyFailure) -> RegistryModel {
        guard let model = current.model(key) else { throw .unknownModel }
        guard model.health.isReady else { throw .notReady(model.health.explanation) }
        if model.locations.contains(where: { $0.sourceKind == .mlxBar }) { throw .alreadyInMLXBar }
        let location = model.primaryLocation
        guard let folder = scans[location.sourceID]?.folders.first(where: { $0.location.path == location.path }) else {
            throw .unknownModel
        }
        let request = ModelCopier.Request(
            sourceRoot: location.modelRoot,
            files: folder.inspection.files,
            modelsDir: configuration.modelsDir,
            folderName: ModelCopier.destinationName(publisher: model.publisher, name: model.name),
            clientID: model.clientID,
            copiedFrom: location.path
        )
        let freeSpace = configuration.freeSpace
        let task = Task.detached(priority: .utility) { () throws -> URL in
            try ModelCopier.copy(request, freeSpace: freeSpace, progress: progress)
        }
        let destination: URL
        do {
            destination = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch let failure as ModelCopyFailure {
            throw failure
        } catch {
            throw .failed(String(describing: error))
        }

        let mlxBarID = SourceID(path: configuration.modelsDir.path)
        await rescan([mlxBarID])
        let real = RegistryFiles.realPath(destination.path) ?? destination.path
        guard let added = current.models.first(where: { $0.key.path == real }) else {
            throw .failed("the copy isn't in the registry after rescanning")
        }
        return added
    }

    // MARK: - Internals

    private struct OrderedSource: Sendable {
        let id: SourceID
        let kind: SourceKind
    }

    private var orderedSources: [OrderedSource] {
        Self.ordered(configuration: configuration, connected: connected)
    }

    private static func ordered(configuration: RegistryConfiguration, connected: [ModelSource]) -> [OrderedSource] {
        var out = [OrderedSource(id: SourceID(path: configuration.modelsDir.path), kind: .mlxBar)]
        for source in connected {
            let id = SourceID(path: source.path)
            if out.contains(where: { $0.id == id }) { continue }
            out.append(OrderedSource(id: id, kind: SourceKind(source.kind)))
        }
        return out
    }

    private var scanOptions: SourceScanner.Options {
        SourceScanner.Options(now: configuration.now(), incompleteWindow: configuration.incompleteWindow)
    }

    private func saveCache() {
        let scans = orderedSources.compactMap { self.scans[$0.id] }
        RegistryStore.saveCache(RegistryCache(scans: scans), dataDir: configuration.dataDir)
    }

    private func publish() {
        current = Self.makeSnapshot(
            sources: orderedSources, scans: scans, scanning: scanning,
            choices: choices, serving: serving, now: configuration.now()
        )
        for c in continuations.values { c.yield(current) }
    }

    private static func makeSnapshot(
        sources: [OrderedSource], scans: [SourceID: SourceScan], scanning: Set<SourceID>,
        choices: RegistryChoices, serving: Set<EngineID>, now: Date
    ) -> RegistrySnapshot {
        let ordered = sources.compactMap { scans[$0.id] }
        let models = RegistryAssembler.assemble(.init(scans: ordered, choices: choices, serving: serving))
        let states = sources.map { source -> SourceState in
            let here = models.filter { $0.locations.contains { $0.sourceID == source.id } }
            return SourceState(
                id: source.id,
                kind: source.kind,
                status: scans[source.id]?.status ?? .unknown,
                isScanning: scanning.contains(source.id),
                lastScanned: scans[source.id]?.scannedAt,
                modelCount: here.filter { $0.health.isReady || $0.health.isIncomplete }.count,
                flaggedCount: here.filter(\.health.isFlagged).count
            )
        }
        return RegistrySnapshot(sources: states, models: models, isScanning: !scanning.isEmpty, generatedAt: now)
    }

    // MARK: - Watching

    private func startWatching() {
        if watcher == nil {
            watcher = SourceWatcher { [weak self] paths in
                Task { await self?.foldersChanged(paths) }
            }
        }
        rewatch()
        if pollTask == nil {
            let interval = configuration.missingSourceCheckInterval
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    guard let self else { return }
                    await self.checkSources()
                }
            }
        }
    }

    private func rewatch() {
        guard let watcher else { return }
        let paths = orderedSources.map(\.id.path).filter { scans[SourceID(path: $0)]?.status == .available }
        guard paths != watchedPaths else { return }
        watchedPaths = paths
        watcher.watch(paths)
    }

    private func foldersChanged(_ paths: [String]) async {
        let sources = orderedSources
        let resolved = sources.map { ($0.id, RegistryFiles.realPath($0.id.path) ?? $0.id.path) }
        var hit = Set<SourceID>()
        for path in paths {
            let p = (path as NSString).standardizingPath
            for (id, real) in resolved {
                let roots = [id.path, real]
                if roots.contains(where: { p == $0 || RegistryFiles.isStrictlyInside(p, $0) || RegistryFiles.isStrictlyInside($0, p) }) {
                    hit.insert(id)
                }
            }
        }
        if hit.isEmpty && !paths.isEmpty { hit = Set(sources.map(\.id)) }
        await rescan(Array(hit))
    }
}
