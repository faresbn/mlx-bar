// SPDX-License-Identifier: Apache-2.0
//
// Downloads a model into mlx-bar's own folder (plan §6, M4), built on
// Hugging Face's own downloader (§12, O1): `hf download`, from optiq's
// environment (huggingface_hub 1.33.0, hf_xet 1.8.0).
//
// In order:
//   1. Check, writing nothing: the Hub's file list with sizes and checksums
//      at the revision; every name safe (R4) and no case collision (R22); the
//      code check (R3), a warning to accept; free disk ≥ the size plus 10%
//      (R18); the model's reservation against mlx-bar's budget, from the
//      Hub's config, a warning to accept if it's too big for this Mac.
//   2. The receipt: `models/<publisher>--<model>.partial/mlx-bar.json`,
//      "downloading", with the revision and every file's size and checksum.
//   3. `hf download <repo> --revision <commit> --local-dir <that folder>`,
//      under the supervising helper (R32), so a quit or crash of mlx-bar
//      stops it. Its environment is mlx-bar's own (below). Progress is the
//      bytes on disk against the receipt. Resuming is running it again,
//      which keeps every finished file; a file cut off part-way starts
//      again from zero (hf 1.33 never reuses a partial file; see
//      DownloadFiles), so its stale partial is deleted first.
//   4. Verify every file against the receipt. Then delete hf's bookkeeping
//      (`.cache/huggingface`), mark the receipt "complete", rename the folder
//      into place, and call `onComplete` so the app rescans the registry.
//
// At launch, after `SupervisorSweep.sweep()` has stopped anything a dead
// mlx-bar left running, `launchCleanup()` offers each `.partial` folder with
// a "downloading" receipt for resuming, and removes only those with no
// readable receipt or a "cancelled" one (R20).
//
// hf's environment: nothing from mlx-bar's own but HOME and the language.
//   HF_HOME                         <data>/downloads/hf-home, so no token or
//                                   cache of yours is read, and nothing is
//                                   written to ~/.cache/huggingface
//   HF_HUB_DISABLE_TELEMETRY=1
//   HF_HUB_DISABLE_PROGRESS_BARS=1
//   HF_HUB_DISABLE_UPDATE_CHECK=1   no PyPI check, no "skills" hint
//   HF_HUB_DISABLE_IMPLICIT_TOKEN=1 unless a token is given, as HF_TOKEN
//                                   (never on the command line)
//   HF_XET_CHUNK_CACHE_SIZE_BYTES=0 Xet's chunk cache off. In hf_xet 1.8.0
//                                   downloads don't build the cache at all
//                                   (every FileDownloadSession::new passes
//                                   None), and a size of 0 makes it refuse
//                                   to initialise (chunk_cache/disk.rs:209),
//                                   so this holds if a later version wires
//                                   it in. Observed: no chunk cache appears
//                                   under HF_HOME/xet during a real download.
//   TMPDIR                          <data>/downloads/tmp

import Darwin
import Foundation
import Synchronization

public struct DownloaderOptions: Sendable {
    public var modelsDir: URL
    /// `hf`'s home and temporary folder live here.
    public var workDir: URL
    public var logsDir: URL
    /// Where `hf` comes from: optiq's current environment.
    public var engines: EngineLayout
    public var supervisor: Supervisor
    public var hub: HubClient
    /// A Hugging Face token, if you added one in Settings.
    public var token: String?
    public var freeSpace: RegistryFreeSpace
    public var budget: @Sendable () -> MemoryBudget
    public var pollInterval: Duration
    /// After a download is in place: the app rescans the registry.
    public var onComplete: @Sendable (URL, ModelReceipt) async -> Void
    public var inheritedEnvironment: [String: String]

    public init(
        modelsDir: URL = AppPaths.modelsDir,
        workDir: URL = AppPaths.baseDir.appendingPathComponent("downloads", isDirectory: true),
        logsDir: URL = AppPaths.logsDir,
        engines: EngineLayout = EngineLayout(),
        supervisor: Supervisor = .appDefault(),
        hub: HubClient = HubClient(),
        token: String? = nil,
        freeSpace: @escaping RegistryFreeSpace = ModelCopier.systemFreeSpace,
        budget: @escaping @Sendable () -> MemoryBudget = { SystemMemory.budget(reserveGB: 3) },
        pollInterval: Duration = .milliseconds(500),
        onComplete: @escaping @Sendable (URL, ModelReceipt) async -> Void = { _, _ in },
        inheritedEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.modelsDir = modelsDir
        self.workDir = workDir
        self.logsDir = logsDir
        self.engines = engines
        self.supervisor = supervisor
        var hub = hub
        if let token { hub.token = token }
        self.hub = hub
        self.token = token
        self.freeSpace = freeSpace
        self.budget = budget
        self.pollInterval = pollInterval
        self.onComplete = onComplete
        self.inheritedEnvironment = inheritedEnvironment
    }

    public var hfHome: URL { workDir.appendingPathComponent("hf-home", isDirectory: true) }
    public var tmpDir: URL { workDir.appendingPathComponent("tmp", isDirectory: true) }

    public var hfExecutable: URL? {
        engines.currentFolder(.optiq)?.appendingPathComponent("bin").appendingPathComponent("hf")
    }
}

public actor Downloader {
    public nonisolated let options: DownloaderOptions

    private struct Job {
        var snapshot: DownloadSnapshot
        var receipt: ModelReceipt
        var task: Task<Void, Never>?
        var process: SupervisedProcess?
        var verifyTask: Task<[String], Never>?
        var cancelRequested = false
        var stopRequested = false
        var samples: [(Date, Int64)] = []
        var tail: [String] = []
    }

    private var jobs: [String: Job] = [:]
    private var watchers: [UUID: AsyncStream<[DownloadSnapshot]>.Continuation] = [:]

    public init(options: DownloaderOptions = DownloaderOptions()) {
        self.options = options
    }

    // MARK: - Snapshots

    public func snapshots() -> [DownloadSnapshot] {
        jobs.values.map(\.snapshot).sorted { $0.startedAt < $1.startedAt }
    }

    public func snapshot(repo: String) -> DownloadSnapshot? { jobs[repo]?.snapshot }

    /// Every change, starting with the current state.
    public func updates() -> AsyncStream<[DownloadSnapshot]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [DownloadSnapshot].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        watchers[id] = continuation
        continuation.yield(snapshots())
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeWatcher(id) }
        }
        return stream
    }

    private func removeWatcher(_ id: UUID) { watchers[id] = nil }

    private func publish() {
        let all = snapshots()
        for w in watchers.values { w.yield(all) }
    }

    private func update(_ repo: String, _ change: (inout DownloadSnapshot) -> Void) {
        guard var job = jobs[repo] else { return }
        change(&job.snapshot)
        job.snapshot.updatedAt = Date()
        jobs[repo] = job
        publish()
    }

    /// Waits until the download stops: complete, failed, interrupted or
    /// cancelled.
    public func waitUntilFinished(repo: String) async -> DownloadSnapshot? {
        if let task = jobs[repo]?.task { await task.value }
        return jobs[repo]?.snapshot
    }

    // MARK: - 1. Check

    public func check(_ request: DownloadRequest) async throws(DownloadError) -> DownloadCheck {
        guard DownloadSafety.isRepo(request.repo) else { throw .invalidRepo(request.repo) }
        guard DownloadSafety.isRevision(request.revision) else { throw .invalidRevision(request.revision) }
        let listing = try await options.hub.listing(repo: request.repo, revision: request.revision)
        try DownloadSafety.checkNames(listing.files.map(\.path))

        let folderName = DownloadSafety.folderName(repo: request.repo)
        let partial = try placement(repo: request.repo, revision: listing.revision, folderName: folderName)
        let receiptFiles = listing.files.map { ModelReceipt.File(path: $0.path, size: $0.size, sha256: $0.sha256, gitOID: $0.gitOID) }
        let onDisk = partial.map { DownloadFiles.bytesOnDisk(folder: $0, files: receiptFiles, partials: false) } ?? 0

        let total = listing.files.reduce(Int64(0)) { $0 + $1.size }
        let needed = Self.neededDisk(total: total, onDisk: onDisk)
        let free = options.freeSpace(Self.existingAncestor(options.modelsDir))
        if let free, free < needed { throw .notEnoughSpace(needed: needed, available: free) }

        var warnings: [DownloadWarning] = []
        if let code = DownloadSafety.codeWarning(files: listing.files, json: listing.jsonFiles) { warnings.append(code) }
        let spec = DownloadSafety.memorySpec(files: listing.files, json: listing.jsonFiles)
        let memory = spec.map { MemoryMath.contextCap($0, budget: options.budget().bytes) }
        if case .tooBig(let needed, let budget) = memory { warnings.append(.tooBigForThisMac(needed: needed, budget: budget)) }

        return DownloadCheck(
            repo: request.repo, revision: listing.revision, files: listing.files, totalBytes: total,
            folderName: folderName, bytesOnDisk: onDisk, neededDiskBytes: needed, freeDiskBytes: free,
            memorySpec: spec, memory: memory, warnings: warnings, gated: listing.gated
        )
    }

    static func neededDisk(total: Int64, onDisk: Int64) -> Int64 {
        max(0, Int64((Double(total) * (1 + RegistryTuning.spaceMargin)).rounded(.up)) - onDisk)
    }

    static func existingAncestor(_ url: URL) -> URL {
        var u = url
        while !FileManager.default.fileExists(atPath: u.path), u.path != "/" { u.deleteLastPathComponent() }
        return u
    }

    /// R22: where this download goes, refusing any name that collides,
    /// ignoring case. Returns the existing `.partial` folder when it's this
    /// same download's (a resume), else nil.
    private func placement(repo: String, revision: String, folderName: String) throws(DownloadError) -> URL? {
        let partialName = folderName + DownloadSafety.partialSuffix
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: options.modelsDir.path)) ?? []
        for name in entries {
            let lower = name.lowercased()
            if name == folderName { throw .alreadyDownloaded(options.modelsDir.appendingPathComponent(name).path) }
            if lower == folderName.lowercased() { throw .nameCollision(existing: name) }
            if lower == partialName.lowercased(), name != partialName { throw .nameCollision(existing: name) }
        }
        guard entries.contains(partialName) else { return nil }
        let partial = options.modelsDir.appendingPathComponent(partialName, isDirectory: true)
        guard let st = DownloadFiles.lstatFile(partial.path), !st.isLink,
              let receipt = DownloadFiles.readReceipt(partial),
              receipt.repo == repo, receipt.revision == revision,
              receipt.status == ModelReceipt.downloading || receipt.status == ModelReceipt.complete
        else { throw .nameCollision(existing: partialName) }
        return partial
    }

    // MARK: - 2–4. Start

    /// Writes the receipt and starts `hf`. Returns once it's running; follow
    /// it with `updates()` or `waitUntilFinished`. Warnings in the check must
    /// be accepted by kind.
    public func start(_ check: DownloadCheck, accepting: Set<DownloadWarning.Kind> = []) throws(DownloadError) {
        let unaccepted = check.warnings.filter { !accepting.contains($0.kind) }
        guard unaccepted.isEmpty else { throw .needsConfirmation(unaccepted) }
        if let job = jobs[check.repo], job.snapshot.isActive { throw .alreadyRunning(check.repo) }
        try DownloadSafety.checkNames(check.files.map(\.path))

        let existing = try placement(repo: check.repo, revision: check.revision, folderName: check.folderName)
        let partial = existing ?? options.modelsDir.appendingPathComponent(check.folderName + DownloadSafety.partialSuffix, isDirectory: true)
        let receipt = DownloadFiles.receipt(for: check, status: ModelReceipt.downloading)
        try preflight(total: check.totalBytes, folder: existing, files: receipt.files ?? [])

        do {
            try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        } catch {
            throw .io("Couldn't create \(partial.path): \(error.localizedDescription)")
        }
        try DownloadFiles.writeReceipt(receipt, to: partial)
        launch(repo: check.repo, revision: check.revision, folder: partial, receipt: receipt)
    }

    /// Check, accept the given warnings, start, and wait. For callers that
    /// don't need the steps apart.
    @discardableResult
    public func download(_ request: DownloadRequest, accepting: Set<DownloadWarning.Kind> = []) async throws(DownloadError) -> URL {
        let checked = try await check(request)
        try start(checked, accepting: accepting)
        guard let done = await waitUntilFinished(repo: checked.repo) else { throw .io("the download vanished") }
        if done.phase == .complete { return done.folder }
        throw done.error ?? .io("the download stopped (\(done.phase.rawValue))")
    }

    /// Runs an interrupted download again from its receipt.
    public func resume(_ pending: PendingDownload) throws(DownloadError) {
        if let job = jobs[pending.repo], job.snapshot.isActive { throw .alreadyRunning(pending.repo) }
        guard let st = DownloadFiles.lstatFile(pending.folder.path), !st.isLink,
              pending.folder.deletingLastPathComponent().standardizedFileURL == options.modelsDir.standardizedFileURL,
              pending.folder.lastPathComponent == DownloadSafety.folderName(repo: pending.repo) + DownloadSafety.partialSuffix,
              let receipt = DownloadFiles.readReceipt(pending.folder), receipt.repo == pending.repo,
              let revision = receipt.revision, let files = receipt.files,
              receipt.status == ModelReceipt.downloading || receipt.status == ModelReceipt.complete
        else { throw .noPendingDownload(pending.repo) }
        try DownloadSafety.checkNames(files.map(\.path))
        _ = try placement(repo: pending.repo, revision: revision, folderName: DownloadSafety.folderName(repo: pending.repo))
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        try preflight(total: total, folder: pending.folder, files: files)
        var downloading = receipt
        downloading.status = ModelReceipt.downloading
        if receipt.status != ModelReceipt.downloading { try DownloadFiles.writeReceipt(downloading, to: pending.folder) }
        launch(repo: pending.repo, revision: revision, folder: pending.folder, receipt: downloading)
    }

    /// `hf` is there, and the disk has room for what's left (R18).
    private func preflight(total: Int64, folder: URL?, files: [ModelReceipt.File]) throws(DownloadError) {
        guard let hf = options.hfExecutable, FileManager.default.isExecutableFile(atPath: hf.path) else {
            throw .downloaderMissing(options.hfExecutable?.path ?? options.engines.root(.optiq).path)
        }
        let onDisk = folder.map { DownloadFiles.bytesOnDisk(folder: $0, files: files, partials: false) } ?? 0
        let needed = Self.neededDisk(total: total, onDisk: onDisk)
        if let free = options.freeSpace(Self.existingAncestor(options.modelsDir)), free < needed {
            throw .notEnoughSpace(needed: needed, available: free)
        }
    }

    private func launch(repo: String, revision: String, folder: URL, receipt: ModelReceipt) {
        // No hf is running on this folder (one job per repo, and the launch
        // sweep stopped any a dead mlx-bar left), so an earlier attempt's
        // partial files can go: hf never reuses them.
        DownloadFiles.removeStalePartials(folder)
        let total = (receipt.files ?? []).reduce(Int64(0)) { $0 + $1.size }
        let now = Date()
        let snapshot = DownloadSnapshot(
            repo: repo, revision: revision, folder: folder, phase: .downloading,
            bytesDone: DownloadFiles.bytesOnDisk(folder: folder, files: receipt.files ?? [], partials: false),
            bytesTotal: total, bytesPerSecond: nil, error: nil, startedAt: now, updatedAt: now
        )
        jobs[repo] = Job(snapshot: snapshot, receipt: receipt)
        publish()
        let task = Task { await self.run(repo) }
        jobs[repo]?.task = task
    }

    // MARK: - Running

    private func run(_ repo: String) async {
        guard let job = jobs[repo] else { return }
        let folder = job.snapshot.folder
        let files = job.receipt.files ?? []

        if !DownloadFiles.allPresent(folder: folder, files: files) {
            guard await transfer(repo, folder: folder, revision: job.snapshot.revision, files: files) else { return }
        }
        guard await verify(repo, folder: folder, files: files) else { return }
        await finish(repo, folder: folder)
    }

    /// Runs `hf` until it exits. True when it finished cleanly.
    private func transfer(_ repo: String, folder: URL, revision: String, files: [ModelReceipt.File]) async -> Bool {
        guard let hf = options.hfExecutable else { fail(repo, .downloaderMissing("optiq")); return false }
        do {
            try FileManager.default.createDirectory(at: options.hfHome, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: options.tmpDir, withIntermediateDirectories: true)
        } catch {
            fail(repo, .io("Couldn't create the downloader's folder: \(error.localizedDescription)"))
            return false
        }
        let command = SupervisedCommand(
            executable: hf,
            arguments: ["download", repo, "--revision", revision, "--local-dir", folder.path],
            environment: Self.hfEnvironment(options),
            workingDirectory: options.hfHome,
            label: "download \(repo)",
            logFile: options.logsDir.appendingPathComponent("download-\(AppPaths.slug(repo)).log")
        )
        let process: SupervisedProcess
        do {
            process = try options.supervisor.start(command)
        } catch {
            fail(repo, .hfFailed(exit: "couldn't start", detail: "\(error)"))
            return false
        }
        jobs[repo]?.process = process
        if jobs[repo]?.cancelRequested == true || jobs[repo]?.stopRequested == true { process.stop() }

        let poll = Task { [interval = options.pollInterval] in
            while !Task.isCancelled {
                let bytes = DownloadFiles.bytesOnDisk(folder: folder, files: files)
                self.progressed(repo, bytes)
                try? await Task.sleep(for: interval)
            }
        }
        for await line in process.lines { appendTail(repo, line) }
        let exit = await process.waitForExit()
        poll.cancel()
        jobs[repo]?.process = nil
        progressed(repo, DownloadFiles.bytesOnDisk(folder: folder, files: files))

        guard let job = jobs[repo] else { return false }
        if job.cancelRequested { return false }      // cancel() finishes the job
        switch exit {
        case .exited(0):
            return true
        case .parentGone, .stoppedOnRequest:
            stopped(repo)
        default:
            if job.stopRequested { stopped(repo); return false }
            fail(repo, .hfFailed(exit: exit.description, detail: Self.reason(from: job.tail) ?? exit.description))
        }
        return false
    }

    private func appendTail(_ repo: String, _ line: String) {
        guard jobs[repo] != nil else { return }
        jobs[repo]!.tail.append(line)
        if jobs[repo]!.tail.count > 40 { jobs[repo]!.tail.removeFirst() }
    }

    private func progressed(_ repo: String, _ bytes: Int64) {
        guard var job = jobs[repo], job.snapshot.phase == .downloading else { return }
        let now = Date()
        job.samples.append((now, bytes))
        // Xet writes in bursts of tens of megabytes, so the speed is over the
        // last 30 seconds, and only once there are 5 seconds of samples.
        job.samples.removeAll { now.timeIntervalSince($0.0) > 30 }
        jobs[repo] = job
        let speed: Double? = {
            guard let first = job.samples.first else { return nil }
            let dt = now.timeIntervalSince(first.0)
            return dt >= 5 ? Double(bytes - first.1) / dt : nil
        }()
        update(repo) { s in
            s.bytesDone = bytes
            s.bytesPerSecond = speed.map { max(0, $0) }
        }
    }

    /// hf's last error line, without its colour codes.
    static func reason(from tail: [String]) -> String? {
        let clean = tail.map { $0.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Hint:") }
        return clean.last(where: { $0.lowercased().contains("error") }) ?? clean.last
    }

    private func verify(_ repo: String, folder: URL, files: [ModelReceipt.File]) async -> Bool {
        update(repo) { s in
            s.phase = .verifying
            s.bytesDone = 0
            s.bytesPerSecond = nil
        }
        let checked = Mutex<Int64>(0)
        let verifyTask = Task.detached(priority: .utility) {
            DownloadFiles.verify(folder: folder, files: files) { n in checked.withLock { $0 = n } }
        }
        jobs[repo]?.verifyTask = verifyTask
        let poll = Task { [interval = options.pollInterval] in
            while !Task.isCancelled {
                let n = checked.withLock { $0 }
                self.update(repo) { s in if s.phase == .verifying { s.bytesDone = n } }
                try? await Task.sleep(for: interval)
            }
        }
        let failed = await verifyTask.value
        poll.cancel()
        jobs[repo]?.verifyTask = nil
        guard let job = jobs[repo], !job.cancelRequested else { return false }
        if job.stopRequested { stopped(repo); return false }
        if !failed.isEmpty {
            DownloadFiles.removeFailed(failed, folder: folder)
            fail(repo, .verificationFailed(failed))
            return false
        }
        update(repo) { s in s.bytesDone = s.bytesTotal }
        return true
    }

    private func finish(_ repo: String, folder: URL) async {
        guard var receipt = jobs[repo]?.receipt else { return }
        update(repo) { $0.phase = .finishing }
        DownloadFiles.removeBookkeeping(folder)
        receipt.status = ModelReceipt.complete
        do {
            try DownloadFiles.writeReceipt(receipt, to: folder)
        } catch {
            fail(repo, error)
            return
        }
        // Into place, refusing a folder that appeared meanwhile (R22).
        let finalName = DownloadSafety.folderName(repo: repo)
        let destination = options.modelsDir.appendingPathComponent(finalName, isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: options.modelsDir.path)) ?? []
        if let clash = entries.first(where: { $0.lowercased() == finalName.lowercased() }) {
            fail(repo, .nameCollision(existing: clash))
            return
        }
        guard Darwin.rename(folder.path, destination.path) == 0 else {
            fail(repo, .io("Couldn't move the download into place: \(String(cString: strerror(errno)))"))
            return
        }
        jobs[repo]?.receipt = receipt
        update(repo) { s in
            s.phase = .complete
            s.folder = destination
            s.bytesDone = s.bytesTotal
        }
        await options.onComplete(destination, receipt)
    }

    private func fail(_ repo: String, _ error: DownloadError) {
        update(repo) { s in
            s.phase = .failed
            s.error = error
            s.bytesPerSecond = nil
        }
    }

    private func stopped(_ repo: String) {
        update(repo) { s in
            s.phase = .interrupted
            s.bytesPerSecond = nil
        }
    }

    // MARK: - Stopping

    /// Cancels a download and removes its folder. Works on a running one, a
    /// failed or interrupted one, or one offered for resuming at launch.
    public func cancel(repo: String) async {
        if var job = jobs[repo] {
            job.cancelRequested = true
            jobs[repo] = job
            job.process?.stop()
            job.verifyTask?.cancel()
            if let task = job.task { await task.value }
        }
        let folder = options.modelsDir.appendingPathComponent(DownloadSafety.folderName(repo: repo) + DownloadSafety.partialSuffix, isDirectory: true)
        Self.discard(folder)
        if jobs[repo] != nil {
            update(repo) { s in
                s.phase = .cancelled
                s.bytesPerSecond = nil
            }
        }
    }

    /// Marks the receipt "cancelled" first, so a crash part-way through the
    /// removal is finished at the next launch, then removes the folder.
    static func discard(_ folder: URL) {
        guard let st = DownloadFiles.lstatFile(folder.path), !st.isLink, folder.lastPathComponent.hasSuffix(DownloadSafety.partialSuffix) else { return }
        if var receipt = DownloadFiles.readReceipt(folder) {
            receipt.status = ModelReceipt.cancelled
            try? DownloadFiles.writeReceipt(receipt, to: folder)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// For quitting: stops every download, leaving each resumable.
    public func stopAll() async {
        for repo in jobs.keys {
            guard var job = jobs[repo], job.snapshot.isActive else { continue }
            job.stopRequested = true
            jobs[repo] = job
            job.process?.stop()
            job.verifyTask?.cancel()
        }
        for job in jobs.values { if let t = job.task { await t.value } }
    }

    // MARK: - Launch

    /// The `.partial` folders: "downloading" ones are offered for resuming;
    /// ones with no readable receipt, or a cancelled one, are removed (R20).
    /// Run after `SupervisorSweep.sweep()`, so no `hf` is still writing.
    public func launchCleanup() -> DownloadLaunchReport {
        var report = DownloadLaunchReport()
        let fm = FileManager.default
        let entries = ((try? fm.contentsOfDirectory(atPath: options.modelsDir.path)) ?? []).sorted()
        for name in entries where name.hasSuffix(DownloadSafety.partialSuffix) {
            let folder = options.modelsDir.appendingPathComponent(name, isDirectory: true)
            guard let st = DownloadFiles.lstatFile(folder.path), !st.isLink else { continue }
            let base = String(name.dropLast(DownloadSafety.partialSuffix.count))
            if let job = jobs.values.first(where: { $0.snapshot.folder.lastPathComponent == name }), job.snapshot.isActive { continue }
            let receipt = DownloadFiles.readReceipt(folder)
            if let receipt, let repo = receipt.repo, let revision = receipt.revision, let files = receipt.files,
               DownloadSafety.isRepo(repo), DownloadSafety.folderName(repo: repo) == base,
               receipt.status == ModelReceipt.downloading || receipt.status == ModelReceipt.complete {
                report.pending.append(PendingDownload(
                    repo: repo, revision: revision, folder: folder,
                    bytesOnDisk: DownloadFiles.bytesOnDisk(folder: folder, files: files, partials: false),
                    bytesTotal: files.reduce(0) { $0 + $1.size }
                ))
                continue
            }
            if receipt == nil || receipt?.status == ModelReceipt.cancelled {
                try? fm.removeItem(at: folder)
                report.removed.append(name)
            }
            // A readable receipt in some other state is left alone.
        }
        return report
    }

    // MARK: - hf's environment

    static func hfEnvironment(_ options: DownloaderOptions) -> [String: String] {
        var env = EngineEnvironment.base(options.inheritedEnvironment)
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["TMPDIR"] = options.tmpDir.path + "/"
        env["PYTHONNOUSERSITE"] = "1"
        env["HF_HOME"] = options.hfHome.path
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        env["HF_HUB_DISABLE_UPDATE_CHECK"] = "1"
        env["HF_XET_CHUNK_CACHE_SIZE_BYTES"] = "0"
        if let token = options.token, !token.isEmpty {
            env["HF_TOKEN"] = token
        } else {
            env["HF_HUB_DISABLE_IMPLICIT_TOKEN"] = "1"
        }
        return env
    }
}
