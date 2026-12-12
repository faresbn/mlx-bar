// SPDX-License-Identifier: Apache-2.0
//
// EngineManager: installs, checks, repairs, updates and rolls back optiq and
// oMLX in mlx-bar's own folder (plan §3, M1).
//
// How an install goes, whatever started it (install, repair, update,
// rollback), always in this order:
//   1. Check the carried files are there and the disk has the estimate plus
//      10% free (R18). Nothing is written before this passes.
//   2. Write the "installing" marker (R19).
//   3. Make sure the private Python is there, build a new environment in a
//      new version folder beside the current one, and install the lock into
//      it: hashes required, ready-made packages only (R5).
//   4. Verify it by loading it (EngineVerifier). If a binary won't load, try
//      the fallbacks: an alternate version listed in the lock, then a source
//      build once Apple's Command Line Tools are there, then stop and name
//      the package (research §5).
//   5. Pause the engine's new requests and let running ones finish, then
//      stop its processes (EngineRuntimeControl, M3 and M5).
//   6. Move the pointer, delete the old folder, remove the marker, resume.
//   7. Empty uv's download cache (after both engines, when they install
//      together).
// Until step 6 the current install is untouched, so a failure anywhere,
// a lost network included, leaves the engine as it was, and says why.
//
// Every command runs under the supervising helper (R32). If mlx-bar goes
// away mid-install, the helper stops uv, and the marker stays for the next
// launch's `resumeInterrupted()`, which finishes the job. A half-built folder
// is never pointed at.
//
// The Settings → Engines pane reads `snapshot()` or `updates()`.

import Foundation

// MARK: - What Settings reads

public enum EngineOperation: String, Sendable, Equatable, Codable {
    case install, repair, update, rollback, check

    public var title: String {
        switch self {
        case .install: return "Installing"
        case .repair: return "Repairing"
        case .update: return "Updating"
        case .rollback: return "Rolling back"
        case .check: return "Checking"
        }
    }
}

public enum EngineStatus: Sendable, Equatable {
    case notInstalled
    /// Installed and passed its checks.
    case installed
    /// Installed, but a check failed since; Repair fixes it.
    case broken(String)
    case working(EngineOperation)
    /// An install was cut off; `resumeInterrupted()` finishes it.
    case interrupted
    /// A package has to be built from source, which needs Apple's Command
    /// Line Tools. `requestCommandLineTools()` opens Apple's installer.
    case needsCommandLineTools(package: String)
}

public struct EngineSnapshot: Sendable, Equatable, Identifiable {
    public var id: EngineID
    public var status: EngineStatus
    /// The installed version, from its install record.
    public var installedVersion: String?
    /// The version folder `current` names (`0.8.2`, or `0.8.2-1` after a
    /// repair).
    public var folderName: String?
    /// The newest version the app carries.
    public var bundledVersion: String?
    public var updateAvailable: Bool
    /// What Roll back installs; nil hides the button.
    public var rollbackVersion: String?
    /// Bytes on disk of the version folder (APFS clones counted in full).
    public var folderBytes: Int64?
    public var progress: InstallProgress?
    public var lastError: String?
    public var lastVerification: EngineVerification?

    public var displayName: String { id.displayName }
    public var isBusy: Bool { if case .working = status { return true }; return false }
    public var canInstall: Bool { !isBusy && installedVersion == nil }
    public var canRepair: Bool { !isBusy && installedVersion != nil }
    public var canRollBack: Bool { !isBusy && rollbackVersion != nil }
}

public struct EngineManagerSnapshot: Sendable, Equatable {
    public var engines: [EngineSnapshot]
    public func engine(_ id: EngineID) -> EngineSnapshot? { engines.first { $0.id == id } }
    public var isBusy: Bool { engines.contains(where: \.isBusy) }
}

// MARK: - The running engines (M3, M5)

/// What an update needs from whoever runs the engines.
public protocol EngineRuntimeControl: Sendable {
    /// Stop taking new requests for the engine, let running ones finish,
    /// then stop its processes. Returns whether it was running.
    func drainAndStop(_ engine: EngineID) async throws -> Bool
    /// Take requests again. If it was running, start it again from the
    /// version `current` now names.
    func resume(_ engine: EngineID, wasRunning: Bool) async
    /// Why the engine's folder can't be swapped now (a download is using
    /// optiq's), or nil.
    func inUse(_ engine: EngineID) async -> String?
}

extension EngineRuntimeControl {
    public func inUse(_ engine: EngineID) async -> String? { nil }
}

/// Until M3 runs engines.
public struct NoEngineRuntime: EngineRuntimeControl {
    public init() {}
    public func drainAndStop(_ engine: EngineID) async -> Bool { false }
    public func resume(_ engine: EngineID, wasRunning: Bool) async {}
}

public enum EngineInstallMode: String, Sendable, Codable {
    case sequential, parallel
}

public enum EngineInstallError: Error, Equatable, CustomStringConvertible {
    case noLock(EngineID, String?)
    case missingAssets([String])
    case notEnoughSpace(needed: Int64, available: Int64)
    case busy(EngineID)
    case notInstalled(EngineID)
    case nothingToRollBackTo(EngineID)
    case commandFailed(step: String, detail: String, package: String?)
    case verificationFailed(String, package: String?)
    case needsCommandLineTools(package: String)
    /// mlx-bar went away while installing; the next launch finishes it.
    case abandoned
    case cancelled
    /// Something is using the engine's folder, so it isn't swapped now.
    case inUse(EngineID, String)

    public var description: String {
        switch self {
        case .noLock(let e, let v): return "mlx-bar doesn't carry \(e.displayName)\(v.map { " \($0)" } ?? "")"
        case .missingAssets(let a): return "files mlx-bar needs to install are missing from the app: \(a.joined(separator: ", "))"
        case .notEnoughSpace(let n, let a):
            return "not enough free disk space: \(EngineInstallError.gb(n)) needed, \(EngineInstallError.gb(a)) free"
        case .busy(let e): return "\(e.displayName) is already being changed"
        case .notInstalled(let e): return "\(e.displayName) isn't installed"
        case .nothingToRollBackTo(let e): return "there's no earlier \(e.displayName) to roll back to"
        case .commandFailed(let step, let detail, let pkg):
            return "\(step) failed\(pkg.map { " on \($0)" } ?? ""): \(detail)"
        case .verificationFailed(let s, let pkg): return "the install didn't pass its checks\(pkg.map { " (\($0))" } ?? ""): \(s)"
        case .needsCommandLineTools(let p): return "\(p) has to be built from source, which needs Apple's Command Line Tools"
        case .abandoned: return "mlx-bar quit during the install; it finishes at the next launch"
        case .cancelled: return "cancelled"
        case .inUse(let e, let why): return "\(e.displayName) can't be changed while \(why); try again when it's done"
        }
    }

    static func gb(_ bytes: Int64) -> String { String(format: "%.1f GB", Double(bytes) / 1e9) }
}

// MARK: - Options

public struct EngineManagerOptions: Sendable {
    /// Free bytes on the volume holding the URL.
    public var freeSpace: @Sendable (URL) -> Int64?
    /// Added to every uv call (tests point uv at an unreachable proxy to
    /// stand in for "network off").
    public var uvExtraEnvironment: [String: String]
    public var installMode: EngineInstallMode
    public var logsDir: URL
    public var commandLineTools: CommandLineTools
    /// Fetches the private Rust toolchain; returns its environment for a
    /// source build. Only used by the second fallback.
    public var rustToolchain: @Sendable (EngineLayout, Supervisor) async throws -> [String: String]
    public var verifyTimeLimit: Int
    public var syncTimeLimit: Int

    /// Plan §12, O7, measured on this Mac on 2026-11-15: cold installs of
    /// both engines (empty engines/ folder, Python included) took 67 s and
    /// 45 s one after the other, 45 s and 31 s at the same time. Parallel
    /// is kept.
    public static let defaultInstallMode: EngineInstallMode = .parallel

    public init(
        freeSpace: @escaping @Sendable (URL) -> Int64? = EngineManagerOptions.volumeFreeSpace,
        uvExtraEnvironment: [String: String] = [:],
        installMode: EngineInstallMode = EngineManagerOptions.defaultInstallMode,
        logsDir: URL = AppPaths.logsDir,
        commandLineTools: CommandLineTools = .system,
        rustToolchain: @escaping @Sendable (EngineLayout, Supervisor) async throws -> [String: String] = RustToolchain.ensure,
        verifyTimeLimit: Int = 180,
        syncTimeLimit: Int = 3600
    ) {
        self.freeSpace = freeSpace
        self.uvExtraEnvironment = uvExtraEnvironment
        self.installMode = installMode
        self.logsDir = logsDir
        self.commandLineTools = commandLineTools
        self.rustToolchain = rustToolchain
        self.verifyTimeLimit = verifyTimeLimit
        self.syncTimeLimit = syncTimeLimit
    }

    public static let volumeFreeSpace: @Sendable (URL) -> Int64? = { url in
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.path != "/" { probe.deleteLastPathComponent() }
        let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }
}

/// Apple's Command Line Tools, which a source build needs.
public struct CommandLineTools: Sendable {
    public var isInstalled: @Sendable (Supervisor) async -> Bool
    /// Opens Apple's own one-click installer.
    public var requestInstall: @Sendable (Supervisor) async -> Void

    public init(isInstalled: @escaping @Sendable (Supervisor) async -> Bool,
                requestInstall: @escaping @Sendable (Supervisor) async -> Void) {
        self.isInstalled = isInstalled
        self.requestInstall = requestInstall
    }

    public static let system = CommandLineTools(
        isInstalled: { supervisor in
            let cmd = SupervisedCommand(
                executable: URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["-p"],
                environment: EngineEnvironment.base(ProcessInfo.processInfo.environment),
                timeLimit: 15, label: "check for Command Line Tools")
            return (try? await supervisor.run(cmd))?.exit.succeeded ?? false
        },
        requestInstall: { supervisor in
            let cmd = SupervisedCommand(
                executable: URL(fileURLWithPath: "/usr/bin/xcode-select"), arguments: ["--install"],
                environment: EngineEnvironment.base(ProcessInfo.processInfo.environment),
                timeLimit: 30, label: "open Apple's Command Line Tools installer")
            _ = try? await supervisor.run(cmd)
        }
    )
}

// MARK: - The manager

public actor EngineManager {
    public nonisolated let layout: EngineLayout
    public nonisolated let catalog: EngineCatalog
    public nonisolated let supervisor: Supervisor
    let runtime: EngineRuntimeControl
    let options: EngineManagerOptions

    private var working: [EngineID: EngineOperation] = [:]
    private var progress: [EngineID: InstallProgress] = [:]
    private var lastError: [EngineID: String] = [:]
    private var broken: [EngineID: String] = [:]
    private var needsTools: [EngineID: String] = [:]
    private var verification: [EngineID: EngineVerification] = [:]
    private var sizes: [EngineID: Int64] = [:]
    private var observers: [UUID: AsyncStream<EngineManagerSnapshot>.Continuation] = [:]
    private var pythonInstalls: [String: Task<Void, Error>] = [:]
    /// An empty-cache that was skipped because another operation was using it.
    private var cachePendingClean = false

    /// The date the lock files were made. Update it with the locks.
    static let sourceBuildCutoff = "2026-11-15T23:59:59Z"

    public init(
        layout: EngineLayout = EngineLayout(),
        catalog: EngineCatalog = .bundled(),
        supervisor: Supervisor = .appDefault(),
        runtime: EngineRuntimeControl = NoEngineRuntime(),
        options: EngineManagerOptions = EngineManagerOptions()
    ) {
        self.layout = layout
        self.catalog = catalog
        self.supervisor = supervisor
        self.runtime = runtime
        self.options = options
    }

    // MARK: Snapshots

    public func snapshot() -> EngineManagerSnapshot {
        EngineManagerSnapshot(engines: EngineID.installable.map(engineSnapshot))
    }

    /// The current snapshot, then a new one after every change.
    public func updates() -> AsyncStream<EngineManagerSnapshot> {
        let (stream, cont) = AsyncStream.makeStream(of: EngineManagerSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        observers[id] = cont
        cont.yield(snapshot())
        cont.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    private func publish() {
        guard !observers.isEmpty else { return }
        let s = snapshot()
        for c in observers.values { c.yield(s) }
    }

    func engineSnapshot(_ e: EngineID) -> EngineSnapshot {
        let record = layout.currentRecord(e)
        let installed = record != nil && layout.currentExecutable(e, name: executableName(e, record: record)) != nil
        let status: EngineStatus
        if let op = working[e] { status = .working(op) }
        else if layout.marker(e) != nil { status = .interrupted }
        else if let p = needsTools[e] { status = .needsCommandLineTools(package: p) }
        else if let b = broken[e] { status = .broken(b) }
        else if installed { status = .installed }
        else if layout.currentFolderName(e) != nil { status = .broken("the install is incomplete") }
        else { status = .notInstalled }
        let bundled = catalog.current(e)?.version
        let version = record?.version
        return EngineSnapshot(
            id: e, status: status, installedVersion: version, folderName: layout.currentFolderName(e),
            bundledVersion: bundled,
            updateAvailable: version != nil && bundled != nil && engineVersionCompare(bundled!, version!) == .orderedDescending,
            rollbackVersion: version.flatMap { catalog.previous(e, before: $0)?.version },
            folderBytes: sizes[e], progress: progress[e], lastError: lastError[e],
            lastVerification: verification[e])
    }

    private func executableName(_ e: EngineID, record: EngineInstallRecord?) -> String {
        if let r = record, let lock = catalog.lock(e, version: r.version) { return lock.executable }
        return e.rawValue
    }

    // MARK: Public operations

    /// Installs whatever isn't installed yet, both engines at once or one
    /// after the other (`options.installMode`), then empties uv's cache.
    public func installAll() async throws {
        let targets = EngineID.installable.filter { layout.currentRecord($0) == nil && working[$0] == nil }
        let locks = try targets.map { e -> EngineLock in
            guard let l = catalog.current(e) else { throw EngineInstallError.noLock(e, nil) }
            return l
        }
        guard !locks.isEmpty else { return }
        try preflightSpace(locks)
        defer { emptyCache() }
        switch options.installMode {
        case .sequential:
            for lock in locks { try await perform(.install, lock: lock, cleanCache: false) }
        case .parallel:
            var failure: Error?
            await withTaskGroup(of: Error?.self) { group in
                for lock in locks {
                    group.addTask { [self] in
                        do { try await self.perform(.install, lock: lock, cleanCache: false); return nil }
                        catch { return error }
                    }
                }
                for await e in group where failure == nil { failure = e }
            }
            if let failure { throw failure }
        }
    }

    /// Installs the newest carried version of one engine.
    public func install(_ e: EngineID) async throws {
        guard let lock = catalog.current(e) else { throw EngineInstallError.noLock(e, nil) }
        if layout.currentRecord(e)?.version == lock.version { return }
        try await perform(layout.currentRecord(e) == nil ? .install : .update, lock: lock, cleanCache: true)
    }

    /// Reinstalls the current version beside the broken one, then swaps.
    public func repair(_ e: EngineID) async throws {
        let version = layout.currentRecord(e)?.version ?? catalog.current(e)?.version
        guard let v = version, let lock = catalog.lock(e, version: v) else { throw EngineInstallError.noLock(e, version) }
        try await perform(.repair, lock: lock, cleanCache: true)
    }

    /// Installs `version` (default: the newest carried) beside the current
    /// one, then swaps.
    public func update(_ e: EngineID, to version: String? = nil) async throws {
        guard let lock = version.map({ catalog.lock(e, version: $0) }) ?? catalog.current(e) else {
            throw EngineInstallError.noLock(e, version)
        }
        try await perform(layout.currentRecord(e) == nil ? .install : .update, lock: lock, cleanCache: true)
    }

    /// Reinstalls the newest carried version older than the installed one.
    public func rollBack(_ e: EngineID) async throws {
        guard let installed = layout.currentRecord(e)?.version else { throw EngineInstallError.notInstalled(e) }
        guard let lock = catalog.previous(e, before: installed) else { throw EngineInstallError.nothingToRollBackTo(e) }
        try await perform(.rollback, lock: lock, cleanCache: true)
    }

    /// Re-runs the checks on the installed engine. A failure marks it broken.
    @discardableResult
    public func check(_ e: EngineID) async -> EngineVerification? {
        guard working[e] == nil, let folder = layout.currentFolder(e),
              let lock = try? EngineLock(contentsOf: folder.appendingPathComponent(EngineLayout.lockCopyName)) else { return nil }
        working[e] = .check
        progress[e] = InstallProgress(step: .checking, detail: "Checking \(e.displayName)")
        publish()
        let v = await verifier.verify(lock, folder: folder, logFile: logURL(e))
        working[e] = nil
        progress[e] = nil
        if cachePendingClean, working.isEmpty { emptyCache() }
        verification[e] = v
        broken[e] = v.passed ? nil : v.summary
        publish()
        return v
    }

    /// At launch, after `SupervisorSweep.sweep()` has stopped whatever the
    /// last launch left running: finishes any install that was cut off, and
    /// deletes version folders nothing points at (one copy of each engine).
    public func resumeInterrupted() async {
        for e in EngineID.installable where working[e] == nil {
            if let marker = layout.marker(e) {
                if marker.folder != layout.currentFolderName(e) {
                    try? FileManager.default.removeItem(at: layout.folder(e, marker.folder))
                }
                layout.removeMarker(e)
                if let lock = catalog.lock(e, version: marker.version) {
                    do { try await perform(marker.operation == .check ? .repair : marker.operation, lock: lock, cleanCache: true) }
                    catch { lastError[e] = String(describing: error) }
                }
            }
            let current = layout.currentFolderName(e)
            for f in layout.versionFolders(e) where f != current {
                try? FileManager.default.removeItem(at: layout.folder(e, f))
            }
        }
        publish()
    }

    /// Opens Apple's Command Line Tools installer, for the source-build
    /// fallback.
    public func requestCommandLineTools() async {
        await options.commandLineTools.requestInstall(supervisor)
    }

    /// Recomputes each engine's folder size.
    public func refreshSizes() async {
        for e in EngineID.installable {
            guard let folder = layout.currentFolder(e) else { sizes[e] = nil; continue }
            sizes[e] = await Task.detached { EngineLayout.allocatedSize(of: folder) }.value
        }
        publish()
    }

    // MARK: The install

    var verifier: EngineVerifier {
        var v = EngineVerifier(supervisor: supervisor, layout: layout)
        v.timeLimit = options.verifyTimeLimit
        return v
    }

    func logURL(_ e: EngineID) -> URL {
        options.logsDir.appendingPathComponent("engine-\(e.rawValue).log")
    }

    private func preflightSpace(_ locks: [EngineLock]) throws {
        let pythons = Set(locks.map(\.python)).filter { !pythonInstalled($0) }
        let needed = Int64(Double(locks.reduce(0) { $0 + $1.diskEstimateBytes } + Int64(pythons.count) * 150_000_000) * 1.1)
        if let free = options.freeSpace(layout.enginesDir), free < needed {
            throw EngineInstallError.notEnoughSpace(needed: needed, available: free)
        }
    }

    func perform(_ op: EngineOperation, lock: EngineLock, cleanCache: Bool) async throws {
        let e = lock.engine
        guard working[e] == nil else { throw EngineInstallError.busy(e) }
        if layout.currentFolderName(e) != nil, let why = await runtime.inUse(e) {
            lastError[e] = EngineInstallError.inUse(e, why).description
            publish()
            throw EngineInstallError.inUse(e, why)
        }
        guard working[e] == nil else { throw EngineInstallError.busy(e) }
        working[e] = op
        lastError[e] = nil
        needsTools[e] = nil
        progress[e] = InstallProgress(step: .preparing, detail: "\(op.title) \(e.displayName) \(lock.version)")
        publish()
        defer {
            working[e] = nil
            progress[e] = nil
            // A clean skipped while this operation was running happens now,
            // once the last one has ended (peer re-check).
            if cachePendingClean, working.isEmpty { emptyCache() }
            publish()
        }

        let missing = catalog.missingAssets(for: lock)
        guard missing.isEmpty else {
            lastError[e] = EngineInstallError.missingAssets(missing).description
            throw EngineInstallError.missingAssets(missing)
        }
        do { try preflightSpace([lock]) } catch {
            lastError[e] = String(describing: error)
            throw error
        }

        let folderName = layout.newFolderName(e, version: lock.version)
        let folder = layout.folder(e, folderName)
        let fm = FileManager.default
        do {
            for dir in [layout.root(e), layout.home(e), layout.cacheDir, layout.uvCacheDir,
                        layout.cacheDir.appendingPathComponent("tmp"), layout.uvHomeDir, options.logsDir] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            BackupExclusion.excludeEngines(layout)
            try layout.writeMarker(
                EngineInstallMarker(operation: op, version: lock.version, folder: folderName, startedAt: Date()), for: e)
        } catch {
            lastError[e] = "can't prepare the engines folder: \(error)"
            throw error
        }

        do {
            try await ensurePython(lock.python, for: e)
            try Task.checkCancellation()

            setProgress(e, InstallProgress(step: .preparing, detail: "Creating the environment"))
            _ = try await uv(e, step: "creating the environment", timeLimit: 120, downloadPython: false,
                             ["venv", "--python", lock.python, "--no-project", folder.path])
            try lock.text.write(to: folder.appendingPathComponent(EngineLayout.lockCopyName), atomically: true, encoding: .utf8)
            let requirements = layout.cacheDir.appendingPathComponent("tmp/\(e.rawValue)-\(lock.version).requirements.txt")
            try lock.requirementsText(assetsDir: catalog.assetsDir).write(to: requirements, atomically: true, encoding: .utf8)

            setProgress(e, InstallProgress(step: .downloading, detail: "Downloading packages"))
            let python = folder.appendingPathComponent("bin/python")
            _ = try await uv(e, step: "installing packages", timeLimit: options.syncTimeLimit, downloadPython: false,
                             ["pip", "sync", "--python", python.path, "--require-hashes", "--no-build", "--strict",
                              requirements.path])
            try Task.checkCancellation()

            setProgress(e, InstallProgress(step: .checking, detail: "Checking \(e.displayName) loads"))
            var result = await verifier.verify(lock, folder: folder, logFile: logURL(e))
            if !result.passed { result = try await fallbacks(lock, folder: folder, python: python, failed: result) }
            verification[e] = result
            guard result.passed else {
                throw EngineInstallError.verificationFailed(result.summary, package: result.failingPackages.first)
            }

            // Checked again before anything changes: a download may have
            // started during the install.
            if layout.currentFolderName(e) != nil, let why = await runtime.inUse(e) { throw EngineInstallError.inUse(e, why) }
            try layout.writeRecord(EngineInstallRecord(
                engine: e, version: lock.version, folder: folderName, python: lock.python,
                lockSHA256: sha256Hex(Data(lock.text.utf8)), installedAt: Date()))

            // Steps 5 and 6: drain, stop, swap, delete, resume.
            setProgress(e, InstallProgress(step: .finishing, detail: "Switching to \(lock.version)"))
            let old = layout.currentFolderName(e)
            let wasRunning = old != nil ? try await runtime.drainAndStop(e) : false
            do {
                // A download may have started while the engine drained
                // (peer re-check); then nothing is swapped.
                if old != nil, let why = await runtime.inUse(e) { throw EngineInstallError.inUse(e, why) }
                try layout.setCurrent(e, folderName: folderName)
            } catch {
                // The old install stays current; requests may use it again.
                if old != nil { await runtime.resume(e, wasRunning: wasRunning) }
                throw error
            }
            // A download that started from the old folder after the last
            // check keeps it until the next change: one spare folder, never
            // one deleted under a running process (peer re-check).
            let usedNow = old == nil ? nil : await runtime.inUse(e)
            if usedNow == nil {
                for f in layout.versionFolders(e) where f != folderName {
                    try? fm.removeItem(at: layout.folder(e, f))
                }
            }
            layout.removeMarker(e)
            await runtime.resume(e, wasRunning: wasRunning)
            broken[e] = nil
            if cleanCache { emptyCache(finishing: e) }
            sizes[e] = await Task.detached { EngineLayout.allocatedSize(of: folder) }.value
        } catch EngineInstallError.abandoned {
            // mlx-bar is going away: leave the marker for the next launch.
            lastError[e] = EngineInstallError.abandoned.description
            throw EngineInstallError.abandoned
        } catch {
            // The current install is untouched; only the new folder goes.
            if layout.currentFolderName(e) != folderName { try? fm.removeItem(at: folder) }
            layout.removeMarker(e)
            if cleanCache { emptyCache(finishing: e) }
            if case EngineInstallError.needsCommandLineTools(let p) = error { needsTools[e] = p }
            let reported: Error = (error is CancellationError) ? EngineInstallError.cancelled : error
            lastError[e] = String(describing: reported)
            throw reported
        }
    }

    private func setProgress(_ e: EngineID, _ p: InstallProgress) {
        progress[e] = p
        publish()
    }

    func pythonInstalled(_ version: String) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.pythonDir.path)) ?? []
        return names.contains { name in
            name.hasPrefix("cpython-\(version)-") &&
                FileManager.default.isExecutableFile(atPath: layout.pythonDir.appendingPathComponent(name).appendingPathComponent("bin/python3").path)
        }
    }

    /// One `uv python install` at a time per version, shared when both
    /// engines install together.
    private func ensurePython(_ version: String, for e: EngineID) async throws {
        if pythonInstalled(version) { return }
        if let running = pythonInstalls[version] { return try await running.value }
        setProgress(e, InstallProgress(step: .downloading, detail: "Downloading Python \(version)"))
        let task = Task { [self] in
            _ = try await self.uv(e, step: "installing Python \(version)", timeLimit: 600, downloadPython: true,
                                  ["python", "install", version])
        }
        pythonInstalls[version] = task
        defer { pythonInstalls[version] = nil }
        try await task.value
    }

    /// Runs uv under the helper, feeding its output to the engine's progress.
    @discardableResult
    func uv(_ e: EngineID, step: String, timeLimit: Int, downloadPython: Bool,
            extraEnvironment: [String: String] = [:], _ args: [String]) async throws -> SupervisedResult {
        var env = EngineEnvironment.uv(layout: layout, downloadPython: downloadPython, extra: options.uvExtraEnvironment)
        for (k, v) in extraEnvironment { env[k] = v }
        let command = SupervisedCommand(
            executable: catalog.uvExecutable, arguments: args, environment: env,
            workingDirectory: layout.cacheDir, timeLimit: timeLimit,
            label: "\(step) for \(e.displayName)", logFile: logURL(e))
        let process = try supervisor.start(command)
        var parser = UVProgressParser()
        var tail: [String] = []
        let exit: SupervisedExit = await withTaskCancellationHandler {
            for await line in process.lines {
                tail.append(line)
                if tail.count > 200 { tail.removeFirst() }
                if parser.consume(line), working[e] != .check {
                    var p = parser.progress
                    if p.step == .preparing { p = progress[e] ?? p }
                    setProgress(e, p)
                }
            }
            return await process.waitForExit()
        } onCancel: {
            process.stop()
        }
        switch exit {
        case .exited(0):
            return SupervisedResult(exit: exit, tail: tail)
        case .parentGone:
            throw EngineInstallError.abandoned
        case .stoppedOnRequest:
            throw EngineInstallError.cancelled
        case .timedOut:
            throw EngineInstallError.commandFailed(step: step, detail: "it ran past its time limit (\(timeLimit) s)", package: parser.errorPackage)
        default:
            let detail = parser.errorLine ?? tail.last ?? exit.description
            throw EngineInstallError.commandFailed(step: step, detail: detail, package: parser.errorPackage)
        }
    }

    // MARK: Fallbacks (research §5)

    private func fallbacks(_ lock: EngineLock, folder: URL, python: URL, failed: EngineVerification) async throws -> EngineVerification {
        let packages = failed.failingPackages
        // A missing flag or a wrong version can't be fixed by rebuilding.
        guard !packages.isEmpty else { return failed }
        let e = lock.engine
        let tmp = layout.cacheDir.appendingPathComponent("tmp")

        // 1. An alternate version the lock lists.
        let alternates = packages.compactMap { lock.alternates[$0] }
        var current = failed
        if !alternates.isEmpty {
            setProgress(e, InstallProgress(step: .installing, detail: "Trying another version of \(packages.joined(separator: ", "))"))
            let file = tmp.appendingPathComponent("\(e.rawValue)-alternates.txt")
            try alternates.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            _ = try await uv(e, step: "installing an alternate version", timeLimit: options.syncTimeLimit, downloadPython: false,
                             ["pip", "install", "--python", python.path, "--require-hashes", "--no-build", "--no-deps",
                              "--reinstall", "-r", file.path])
            current = await verifier.verify(lock, folder: folder, logFile: logURL(e))
            if current.passed { return current }
        }

        // 2. A source build, which needs Apple's Command Line Tools.
        let toBuild = current.failingPackages.isEmpty ? packages : current.failingPackages
        guard await options.commandLineTools.isInstalled(supervisor) else {
            throw EngineInstallError.needsCommandLineTools(package: toBuild.joined(separator: ", "))
        }
        setProgress(e, InstallProgress(step: .installing, detail: "Building \(toBuild.joined(separator: ", ")) from source"))
        let rustEnv = try await options.rustToolchain(layout, supervisor)
        let lines = toBuild.compactMap { lock.requirementLine(for: $0, assetsDir: catalog.assetsDir) }
        let file = tmp.appendingPathComponent("\(e.rawValue)-source-build.txt")
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        var env = rustEnv
        env["CARGO_PROFILE_RELEASE_STRIP"] = "false"
        env["RUSTFLAGS"] = "-C strip=none"
        // The package itself is hash-checked; the tools its build pulls from
        // PyPI aren't in the lock. They're held to what was published by the
        // time the locks were made, so a newly published build tool can't
        // slip in (commit security review, 2026-11-15).
        var args = ["pip", "install", "--python", python.path, "--require-hashes", "--no-deps", "--reinstall",
                    "--exclude-newer", Self.sourceBuildCutoff]
        for p in toBuild { args += ["--no-binary", p] }
        args += ["-r", file.path]
        _ = try await uv(e, step: "building from source", timeLimit: options.syncTimeLimit, downloadPython: false,
                         extraEnvironment: env, args)
        current = await verifier.verify(lock, folder: folder, logFile: logURL(e))
        // 3. Otherwise the caller stops and names the package.
        return current
    }

    // MARK: The cache

    /// uv's download cache, Python downloads and temp files. The app carries
    /// what can't be fetched again, so the cache would only be a second copy
    /// (plan §3). Left alone while another engine's operation still uses it
    /// (its requirements file, uv's cache, temp files); that operation, or
    /// `installAll`, empties it when it ends (consultation 7).
    func emptyCache(finishing e: EngineID? = nil) {
        guard working.keys.allSatisfy({ $0 == e }) else { cachePendingClean = true; return }
        cachePendingClean = false
        let fm = FileManager.default
        let dir = layout.cacheDir
        guard fm.fileExists(atPath: dir.path) else { return }
        // uv marks some cache files read-only; make them writable first.
        if let walker = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let url as URL in walker {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// Bytes left in uv's cache folder (zero after every install).
    public nonisolated func cacheBytes() -> Int64 {
        EngineLayout.allocatedSize(of: layout.cacheDir)
    }
}
