// SPDX-License-Identifier: Apache-2.0
//
// The one owner of what's loaded (plan §5, M3; §11 R26, R27).
//
// The front door and the menu both come here. A request:
//   1. looks its model up in the registry (unknown → 404)
//   2. takes its engine's lease, waiting its turn (FIFO, time-limited,
//      given up if the client leaves)
//   3. with the lease held, checks what's resident; if the model isn't, it
//      goes through the gate, which may ask; an optiq swap is weighed as if
//      the old model were already gone
//   4. gets the engine's address and key, and relays
//   5. releases the lease when the answer finishes, fails or is cancelled
// Lock order is always lease, then gate (R27).
//
// The context cap is fixed per model on this Mac: the largest context that
// fits the whole budget with the model alone (MemoryMath.contextCap). It
// changes only when the budget does.

import Foundation
import Synchronization

// MARK: - Asking

public struct LoadQuestion: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let modelID: String
    public let verdict: GateVerdict
    public let reason: String
    /// Over budget: the idle models offered for unloading, which together
    /// make room. Pressure critical: the one model offered.
    public let unloadCandidates: [String]
    public var unloadCandidate: String? { unloadCandidates.first }
    /// Who asked: a client app, or you from the menu.
    public let fromClient: Bool
}

public enum LoadAnswer: Sendable, Equatable {
    case cancel
    /// Over budget: unload the offered model, then check again.
    case unloadAndLoad
    /// Other apps or pressure at warning: load anyway.
    case loadAnyway
}

public struct LoadReply: Sendable, Equatable {
    public var answer: LoadAnswer
    /// "Don't ask again": the app saves it to config.
    public var dontAskAgain: Bool
    public init(_ answer: LoadAnswer, dontAskAgain: Bool = false) {
        self.answer = answer
        self.dontAskAgain = dontAskAgain
    }
}

/// The app shows the panel and the notification; the first answer counts.
public protocol LoadAsker: Sendable {
    func ask(_ question: LoadQuestion) async -> LoadReply?
    /// The question was settled elsewhere or timed out; take it down.
    func withdraw(_ id: UUID) async
}

// MARK: - Errors the front door turns into HTTP

public enum ServingError: Error, Equatable, CustomStringConvertible {
    case unknownModel(String)
    case tooBig(model: String, needed: Int64, budget: Int64)
    case notLoadable(model: String, why: String)
    case declined(String)
    case engineFailed(String)
    case busy(String)

    public var description: String {
        switch self {
        case .unknownModel(let m): "There's no model called \(m) in mlx-bar."
        case .tooBig(let m, let needed, let budget):
            "\(m) is too big for this Mac: it needs \(MemoryUnits.label(needed)) and mlx-bar's budget is \(MemoryUnits.label(budget))."
        case .notLoadable(let m, let why): "\(m) can't be loaded: \(why)"
        case .declined(let why): why
        case .engineFailed(let why): why
        case .busy(let why): why
        }
    }

    public var httpStatus: Int {
        switch self {
        case .unknownModel: 404
        case .tooBig, .notLoadable: 400
        case .declined, .busy: 503
        case .engineFailed: 502
        }
    }
}

// MARK: - What the core serves

public struct ServedModel: Sendable, Equatable {
    public let id: String
    public let engine: EngineID
    public let contextCap: Int
    public let reservation: Int64
    public let vision: Bool
    /// From the model's generation config when it says; nil otherwise.
    public let thinkingDefault: Bool?
    public let created: Int
    /// Chat, or embedding (M5): embedding models aren't listed to clients
    /// unless you switch that on (plan §12, O8).
    public var category: ModelCategory = .chat
}

public struct ResidentModel: Sendable, Equatable {
    public let id: String
    public let engine: EngineID
    public let reservation: Int64
    public let measured: Int64?
    public let contextCap: Int
}

public struct ServingSnapshot: Sendable, Equatable {
    public var resident: [ResidentModel] = []
    public var loading: String?
    public var lastError: String?
    public var lastNotice: String?
    public var budget: Int64 = 0
    public var counted: Int64 = 0
    public var pressure: MemoryPressure = .normal
    public init() {}
}

/// A request's hold on an engine. Release it exactly once.
public struct EngineSession: Sendable {
    public let modelID: String
    public let engine: EngineID
    public let baseURL: URL
    public let apiKey: String
    let token: UInt64
    /// The name the engine knows the model by, when it differs (oMLX: its
    /// folder name).
    public var engineModelID: String? = nil
}

/// What the core needs to know about a model, from the registry.
public struct ServableModel: Sendable {
    public let id: String
    public let facts: DiscoveredModel
    public let sizeBytes: Int64
    public let vision: Bool
    public let canLoad: Bool
    public let loadBlockers: [String]
    public let engine: EngineID?
    public let created: Date?
    public let category: ModelCategory
    /// oMLX knows a model by its folder name only; nil when it can't run on
    /// oMLX in place (a name collision, plan §7).
    public let omlxID: String?
    /// The fingerprint of the code the registry found in the folder (and
    /// you allowed, if it can load), or nil when it found none (R3).
    public let codeFingerprint: String?

    public init(id: String, facts: DiscoveredModel, sizeBytes: Int64, vision: Bool, canLoad: Bool,
                loadBlockers: [String], engine: EngineID?, created: Date?,
                category: ModelCategory = .chat, omlxID: String? = nil, codeFingerprint: String? = nil) {
        self.codeFingerprint = codeFingerprint
        self.category = category
        self.omlxID = omlxID
        self.id = id
        self.facts = facts
        self.sizeBytes = sizeBytes
        self.vision = vision
        self.canLoad = canLoad
        self.loadBlockers = loadBlockers
        self.engine = engine
        self.created = created
    }
}

public struct ServingSettings: Sendable, Equatable {
    public var askBeforeLoading: Bool
    public var idleUnloadMinutes: Int
    public var reserveGB: Double
    public var overrides: [String: ModelOverride]
    public var listEmbeddingModels: Bool = false

    public init(askBeforeLoading: Bool, idleUnloadMinutes: Int, reserveGB: Double, overrides: [String: ModelOverride]) {
        self.askBeforeLoading = askBeforeLoading
        self.idleUnloadMinutes = idleUnloadMinutes
        self.reserveGB = reserveGB
        self.overrides = overrides
    }

    public init(_ config: AppConfig) {
        self.init(askBeforeLoading: config.askBeforeLoading, idleUnloadMinutes: config.idleUnloadMinutes,
                  reserveGB: config.memoryReserveGB, overrides: config.modelOverrides)
        self.listEmbeddingModels = config.listEmbeddingModels
    }
}

/// Which figure check 2 uses for what the Mac can spare (plan §5, O5).
public enum SpareFigure: String, Sendable, Codable {
    /// free + purgeable
    case strict
    /// the kernel's own estimate, file cache included
    case kernelAvailable
}

// MARK: - The core

public actor ServingCore {
    public static let questionTimeout: Duration = .seconds(60)
    public static let leaseTimeout: Duration = .seconds(600)

    let optiq: OptiqEngine
    let optiqLease = EngineLease(engine: .optiq)
    /// Apple's model (M4): in mlx-bar's own process, with its own lease, so
    /// it and optiq don't wait on each other (plan §6).
    public nonisolated let apple: AppleBridge?
    private let appleLease = EngineLease(engine: .apple)
    /// oMLX (M5): several models in one process, one lease for all of it
    /// (plan §12, O3).
    public nonisolated let omlx: OmlxEngine?
    let omlxLease = EngineLease(engine: .omlx)
    let omlxFolders: @Sendable () async -> OmlxFolders
    /// The code fingerprint of a model folder right now (R3).
    let currentCode: @Sendable (URL) async -> String?
    /// Each embedding model's measured peak working memory for a full batch,
    /// by model id, stored in the data folder (plan §7).
    var embeddingPeaks: [String: Int64] = [:]
    /// The name oMLX knows each resident model by, recorded at load, so an
    /// unload never depends on today's registry.
    var omlxResident: [String: String] = [:]
    let peaksURL: URL
    private var appleRelease: Task<Void, Never>?
    public static let appleID = "apple/on-device"
    let models: @Sendable () async -> [ServableModel]
    private let asker: LoadAsker
    let sample: @Sendable () -> MemorySample
    let budgetFor: @Sendable (Double) -> MemoryBudget
    private let spareFigure: SpareFigure
    /// How long a request waits for your answer. Tests shorten it.
    private let askTimeout: Duration

    var settings: ServingSettings
    /// Every change can move what oMLX may use, so each one re-checks its
    /// ceiling (plan §7).
    var ledger = Ledger() { didSet { omlxCeilingMayHaveMoved() } }
    /// The one task bringing oMLX's ceiling up to date, if any.
    var ceilingSync: Task<Void, Never>?
    /// Leases held while an engine's folder is swapped (ServingCore+Runtime).
    var heldForSwap: [EngineID: UInt64] = [:]
    /// How many `stopEverything` calls are running; while any is, nothing
    /// new is admitted. A count, so overlapping stops share one lifetime.
    var stops = 0
    var stopping: Bool { stops > 0 }
    var caps: [String: Int] = [:]
    /// The cap each resident model's engine was started with.
    var enforcedCaps: [String: Int] = [:]
    var coldLoadInProgress = false
    /// How long an admission waits behind another engine's cold load.
    /// Tests shorten it (setColdLoadWaitLimitForTesting).
    var coldLoadWaitLimit: Duration = ServingCore.leaseTimeout
    var idleTimers: [String: Task<Void, Never>] = [:]
    private var lastUsed: [String: ContinuousClock.Instant] = [:]
    var snapshotValue = ServingSnapshot()
    private var watchers: [UUID: AsyncStream<ServingSnapshot>.Continuation] = [:]

    public init(
        optiq: OptiqEngine,
        settings: ServingSettings,
        spareFigure: SpareFigure,
        models: @escaping @Sendable () async -> [ServableModel],
        asker: LoadAsker,
        sample: @escaping @Sendable () -> MemorySample = { SystemMemory.sample() },
        budget: @escaping @Sendable (Double) -> MemoryBudget = { SystemMemory.budget(reserveGB: $0) },
        questionTimeout: Duration = ServingCore.questionTimeout,
        apple: AppleBridge? = nil,
        omlx: OmlxEngine? = nil,
        omlxFolders: @escaping @Sendable () async -> OmlxFolders = { OmlxFolders(modelDirs: [AppPaths.modelsDir], hfCache: nil) },
        currentCode: @escaping @Sendable (URL) async -> String? = { url in
            await Task.detached(priority: .userInitiated) { ModelCodeCheck.currentFingerprint(url) }.value
        },
        peaksURL: URL = AppPaths.baseDir.appendingPathComponent("embedding-peaks.json")
    ) {
        self.optiq = optiq
        self.apple = apple
        self.omlx = omlx
        self.omlxFolders = omlxFolders
        self.currentCode = currentCode
        self.peaksURL = peaksURL
        if let data = FileManager.default.contents(atPath: peaksURL.path),
           let peaks = try? JSONDecoder().decode([String: Int64].self, from: data) {
            self.embeddingPeaks = peaks
        }
        self.settings = settings
        self.spareFigure = spareFigure
        self.models = models
        self.asker = asker
        self.sample = sample
        self.budgetFor = budget
        self.askTimeout = questionTimeout
    }

    // MARK: Settings and snapshots

    /// A model's category, for checks made before anything loads.
    public func category(of modelID: String) async -> ModelCategory? {
        let all = await models()
        return Self.pick(modelID, from: all)?.category
    }

    /// "List embedding models to clients" (plan §12, O8), off by default.
    public var listsEmbeddingModels: Bool { settings.listEmbeddingModels }

    public func update(settings new: ServingSettings) {
        if new.reserveGB != settings.reserveGB { caps = [:] }   // the budget moved
        settings = new
        omlxCeilingMayHaveMoved()
        publish()
    }

    public var snapshot: ServingSnapshot { snapshotValue }

    public func updates() -> AsyncStream<ServingSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            continuation.yield(snapshotValue)
            watchers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.dropWatcher(id) } }
        }
    }

    private func dropWatcher(_ id: UUID) { watchers[id] = nil }

    func publish() {
        let budget = budgetFor(settings.reserveGB).bytes
        snapshotValue.budget = budget
        snapshotValue.counted = ledger.totalCounted()
        snapshotValue.pressure = sample().pressure
        snapshotValue.resident = ledger.entries.map {
            ResidentModel(id: $0.modelID, engine: $0.engine, reservation: $0.reservation,
                          measured: ledger.measured[$0.engine], contextCap: enforcedCaps[$0.modelID] ?? 0)
        }
        for continuation in watchers.values { continuation.yield(snapshotValue) }
    }

    func notice(_ text: String) {
        snapshotValue.lastNotice = text
        publish()
    }

    func fail(_ error: ServingError) -> ServingError {
        snapshotValue.lastError = error.description
        publish()
        return error
    }

    // MARK: The catalogue (GET /v1/models)

    /// Every chat model the registry can run now, with its cap. Too-big
    /// models, flagged ones, models with unallowed code and missing sources
    /// are left out.
    public func catalog(includeEmbeddings: Bool = false) async -> [ServedModel] {
        let budget = budgetFor(settings.reserveGB).bytes
        var out: [ServedModel] = []
        for m in await models() where m.canLoad {
            if m.engine == .omlx, omlx != nil, m.omlxID != nil, m.category == .embedding {
                guard includeEmbeddings else { continue }
                let reservation = embeddingReservation(m)
                guard reservation + ledger.overhead(for: .omlx) <= budget else { continue }
                out.append(ServedModel(id: m.id, engine: .omlx, contextCap: m.facts.nativeContext ?? 8_192,
                                       reservation: reservation, vision: false, thinkingDefault: nil,
                                       created: Int((m.created ?? Date()).timeIntervalSince1970), category: .embedding))
                continue
            }
            let runnable = m.engine == .optiq || (m.engine == .omlx && omlx != nil && m.omlxID != nil)
            guard runnable, m.category == .chat else { continue }
            guard case .fits(var cap, let reservation) = contextCap(for: m, budget: budget) else { continue }
            // A resident model's engine enforces the cap it started with, so
            // that's the one clients see until it reloads (a budget change
            // applies at the next load).
            if ledger.entry(m.id) != nil, let enforced = enforcedCaps[m.id] { cap = enforced }
            out.append(ServedModel(
                id: m.id, engine: m.engine ?? .optiq, contextCap: cap, reservation: reservation, vision: m.vision,
                thinkingDefault: Self.thinkingDefault(m.facts.path), created: Int((m.created ?? Date()).timeIntervalSince1970)
            ))
        }
        if let apple, await apple.availability().isAvailable, let cap = await apple.maxModelLen() {
            let availability = await apple.availability()
            out.append(ServedModel(
                id: Self.appleID, engine: .apple, contextCap: cap, reservation: MemoryMath.appleReservation,
                vision: availability.vision, thinkingDefault: nil, created: 0
            ))
        }
        return out.sorted { $0.id < $1.id }
    }

    func contextCap(for m: ServableModel, budget: Int64) -> ContextCap {
        if let spec = spec(for: m) {
            let result = MemoryMath.contextCap(spec, budget: budget, engineOverhead: ledger.overhead(for: m.engine ?? .optiq),
                                               engine: m.engine ?? .optiq)
            if case .fits(let tokens, _) = result { caps[m.id] = tokens }
            return result
        }
        return .tooBig(needed: m.sizeBytes, budget: budget)
    }

    /// Read fresh each time (two small files and a folder listing): a cache
    /// keyed by path went stale when a model's files changed in place
    /// (consultation 7). The quantized cache counts only if the model's
    /// settings leave it on, as the launch does.
    func spec(for m: ServableModel) -> ModelMemorySpec? {
        let useKV = settings.overrides[m.id]?.kvConfig != false
        return try? ModelMemorySpec.read(modelDirectory: m.facts.path, useKVConfig: useKV)
    }

    /// A client's model name: exact, else the one model that matches when
    /// case is ignored. Two that differ only in case are refused rather than
    /// one picked (R22, consultation 7).
    static func pick(_ modelID: String, from all: [ServableModel]) -> ServableModel? {
        if let exact = all.first(where: { $0.id == modelID }) { return exact }
        let folded = all.filter { $0.id.lowercased() == modelID.lowercased() }
        return folded.count == 1 ? folded[0] : nil
    }

    /// A model still counted on another engine (its engine changed: oMLX was
    /// installed, or a model fell back to optiq) is unloaded there first, so
    /// two copies never run with one counted. If it's answering there, the
    /// request is told so (consultation 7).
    func unloadFromOtherEngine(_ m: ServableModel, for engine: EngineID) async throws {
        guard let entry = ledger.entry(m.id), entry.engine != engine else { return }
        guard await unloadVictim(m.id, for: engine) else {
            throw ServingError.busy("\(m.id) is answering on \(entry.engine.rawValue); try again when it's done.")
        }
        notice("Moved \(m.id) from \(entry.engine.rawValue) to \(engine.rawValue).")
    }

    /// `thinking_default` from the model's generation config, when it says.
    static func thinkingDefault(_ dir: URL) -> Bool? {
        guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent("generation_config.json").path),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return (obj["enable_thinking"] as? Bool) ?? (obj["thinking_default"] as? Bool)
    }

    // MARK: Sessions (POST /v1/chat/completions)

    /// Steps 1–4. The caller relays, then calls `release`.
    public func acquire(modelID: String) async throws -> EngineSession {
        guard !stopping else { throw fail(.busy("mlx-bar is stopping its engines.")) }
        let all = await models()
        guard let m = Self.pick(modelID, from: all) else {
            throw fail(.unknownModel(modelID))
        }
        guard m.canLoad else { throw fail(.notLoadable(model: m.id, why: m.loadBlockers.joined(separator: " "))) }
        let engine: EngineID
        switch m.engine {
        case .optiq: engine = .optiq
        case .omlx where omlx != nil:
            guard m.omlxID != nil else {
                throw fail(.notLoadable(model: m.id, why: "another model has the same folder name, and oMLX knows models by folder name. Copy it into mlx-bar to run it."))
            }
            engine = .omlx
        default:
            throw fail(.notLoadable(model: m.id, why: "it needs oMLX, which isn't installed."))
        }

        let lease = engine == .omlx ? omlxLease : optiqLease
        let token = try await lease.acquire(timeout: Self.leaseTimeout)
        do {
            if engine == .omlx { try await ensureLoadedOmlx(m, fromClient: true) } else { try await ensureLoaded(m, fromClient: true) }
            // A client that left while this loaded gets no session.
            try Task.checkCancellation()
            let url = engine == .omlx ? await omlx?.baseURL : await optiq.baseURL
            guard let url else { throw ServingError.engineFailed("\(engine.rawValue) isn't answering.") }
            let key = engine == .omlx ? (await omlx?.apiKey ?? "") : await optiq.apiKey
            idleTimers[m.id]?.cancel()
            ledger.update(m.id) { $0.busy = true; $0.lastUsed = Date() }
            // A request that went through makes an earlier failure stale
            // (running check, 2026-11-16).
            snapshotValue.lastError = nil
            // oMLX's own name for the model, found by its folder at load.
            return EngineSession(modelID: m.id, engine: engine, baseURL: url, apiKey: key, token: token,
                                 engineModelID: engine == .omlx ? (omlxResident[m.id] ?? m.omlxID) : nil)
        } catch {
            await lease.release(token)
            if let e = error as? ServingError { throw fail(e) }
            throw error
        }
    }

    /// Step 5: the answer finished, failed or was cancelled.
    public func release(_ session: EngineSession, engineStalled: Bool = false, embeddingInputs: Int? = nil) async {
        ledger.update(session.modelID) { $0.busy = false; $0.lastUsed = Date() }
        if engineStalled {
            // R15: a stall marks the engine unhealthy; it's restarted on the
            // next request.
            if session.engine == .omlx {
                await omlx?.stop()
                for e in ledger.entries where e.engine == .omlx { ledger.remove(e.modelID); omlxResident[e.modelID] = nil }
            } else {
                await optiq.stop()
                ledger.remove(session.modelID)
            }
            notice("\(session.engine.rawValue) stopped answering, so mlx-bar stopped it. The next request reloads \(session.modelID).")
        } else {
            let before = ledger.measured[session.engine]
            await measure(session.engine)
            if session.engine == .omlx { await notePeakIfAlone(session.modelID, before: before, inputs: embeddingInputs) }
            scheduleIdleUnload(session.modelID)
        }
        await (session.engine == .omlx ? omlxLease : optiqLease).release(session.token)
        publish()
    }

    // MARK: Loading through the gate

    func ensureLoaded(_ m: ServableModel, fromClient: Bool) async throws {
        // Something resident that optiq dropped on its own (a crash) leaves
        // the ledger: the next load starts clean.
        if let resident = ledger.entries.first(where: { $0.engine == .optiq }), await optiq.residentModelID != resident.modelID {
            ledger.remove(resident.modelID)
        }
        try await unloadFromOtherEngine(m, for: .optiq)
        if await optiq.residentModelID == m.id, ledger.entry(m.id) != nil { return }

        let budget = budgetFor(settings.reserveGB).bytes
        guard case .fits(let cap, let reservation) = contextCap(for: m, budget: budget) else {
            if case .tooBig(let needed, let b) = contextCap(for: m, budget: budget) {
                throw ServingError.tooBig(model: m.id, needed: needed, budget: b)
            }
            throw ServingError.tooBig(model: m.id, needed: m.sizeBytes, budget: budget)
        }
        // optiq holds one model: asking for another replaces it.
        let replacing = Set(ledger.entries.filter { $0.engine == .optiq }.map(\.modelID))
        let request = GateRequest(modelID: m.id, engine: .optiq, reservation: reservation, replacing: replacing)

        try await admit(request, model: m.id, fromClient: fromClient)

        // Admitted: the reservation is recorded in the same step as the last
        // check (inside `admit`), and the cold load is ours.
        defer { coldLoadInProgress = false; snapshotValue.loading = nil; publish() }
        // Checked before anything is swapped out: a refusal leaves the model
        // optiq holds now counted, since it keeps running (peer re-check).
        do {
            try await confirmStillLoadable(m)
        } catch {
            ledger.remove(m.id)
            throw error
        }
        for id in replacing where id != m.id {
            ledger.remove(id)
            notice("Swapped \(id) out of optiq for \(m.id).")
        }
        snapshotValue.loading = m.id
        publish()
        do {
            try await optiq.start(model: m.facts, override: settings.overrides[m.id] ?? .empty,
                                  contextCap: cap, sizeBytes: m.sizeBytes)
        } catch is CancellationError {
            // The client left mid-load: optiq was stopped by `start`.
            ledger.remove(m.id)
            throw CancellationError()
        } catch {
            ledger.remove(m.id)
            throw ServingError.engineFailed(String(describing: error))
        }
        caps[m.id] = cap
        enforcedCaps[m.id] = cap
        await measure(.optiq)
    }

    /// R3 after the waits: the lease, the gate's question and another
    /// engine's cold load can each take minutes, and a model's permission to
    /// run its own code, or its folder, can change meanwhile. So it's read
    /// again just before the engine is given the folder (consultation 7).
    func confirmStillLoadable(_ m: ServableModel) async throws {
        // A request that was already waiting when a stop began is refused
        // here, just before the engine is given anything (peer re-check).
        guard !stopping else { throw ServingError.busy("mlx-bar is stopping its engines.") }
        let now = await models().first { $0.id == m.id }
        guard !stopping else { throw ServingError.busy("mlx-bar is stopping its engines.") }
        guard let now, now.canLoad, now.facts.path == m.facts.path else {
            let why = now.map { $0.loadBlockers.joined(separator: " ") } ?? ""
            throw ServingError.notLoadable(model: m.id, why: why.isEmpty ? "it changed while it waited to load." : why)
        }
        // The folder itself, read afresh: code added or changed since the
        // registry's last scan isn't run (Fares, 2026-11-16).
        let path = m.facts.path
        let code = await currentCode(path)
        guard code == now.codeFingerprint else {
            throw ServingError.notLoadable(model: m.id, why: code == nil
                ? "its folder changed while it waited to load; try again."
                : "its folder now contains code mlx-bar hasn't checked (or that changed since you allowed it). Look at Settings → Models, then try again.")
        }
    }

    /// Runs the gate until it admits, asking when it must. Throws when the
    /// load is declined, times out or the client leaves.
    func admit(_ request: GateRequest, model: String, fromClient: Bool) async throws {
        var loadAnyway = false
        var unloadedOnce = false
        let waitStarted = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            let budget = budgetFor(settings.reserveGB).bytes
            let s = sample()
            let spare = spareFigure == .strict ? s.strictSpare : s.kernelAvailable
            let verdict = Gate.evaluate(request, ledger: ledger, budget: budget,
                                        system: SystemConditions(spareBytes: spare, pressure: s.pressure),
                                        coldLoadInProgress: coldLoadInProgress, loadAnyway: loadAnyway)
            switch GatePolicy.action(for: verdict, askBeforeLoading: settings.askBeforeLoading) {
            case .load:
                // Recorded in the same step as the check that passed.
                coldLoadInProgress = true
                ledger.add(LedgerEntry(modelID: request.modelID, engine: request.engine, reservation: request.reservation))
                return
            case .wait:
                // Another engine's cold load; bounded, so a request can't
                // wait for ever behind a run of loads (R27, M5 review).
                if ContinuousClock.now - waitStarted > coldLoadWaitLimit {
                    throw ServingError.busy("Another model has been loading for too long; try again shortly.")
                }
                try await Task.sleep(for: .milliseconds(500))
            case .fail(let why):
                throw ServingError.declined(why)
            case .loadAnywayWithNotice:
                notice("Loaded \(model) although other apps are using memory (\"Don't ask again\" is on).")
                loadAnyway = true
            case .unloadThenRecheck(let victims):
                guard !unloadedOnce else {
                    throw ServingError.declined(GatePolicy.reason(verdict, model: model) + " Unloading other models didn't make room.")
                }
                unloadedOnce = true
                for victim in victims {
                    guard await unloadVictim(victim, for: request.engine) else {
                        throw ServingError.declined(GatePolicy.reason(verdict, model: model) + " \(victim) is answering a request, so it wasn't unloaded.")
                    }
                    notice("Unloaded \(victim) to make room for \(model).")
                }
            case .ask(let v):
                // After an unload, still over budget: fail with the reason
                // rather than ask again, since nothing more is unloaded.
                if unloadedOnce, case .overBudget = v {
                    throw ServingError.declined(GatePolicy.reason(v, model: model) + " Unloading another model didn't make room.")
                }
                let candidates: [String] = if case .overBudget(_, let unloadable) = v { unloadable } else { [] }
                let question = LoadQuestion(id: UUID(), modelID: model, verdict: v,
                                            reason: GatePolicy.reason(v, model: model),
                                            unloadCandidates: candidates, fromClient: fromClient)
                let reply = try await ask(question)
                if reply.dontAskAgain { settings.askBeforeLoading = false }
                switch reply.answer {
                case .cancel:
                    throw ServingError.declined("Not loaded: \(question.reason)")
                case .loadAnyway:
                    if case .overBudget = v { throw ServingError.declined(question.reason) }
                    loadAnyway = true
                case .unloadAndLoad:
                    guard !candidates.isEmpty, !unloadedOnce else { throw ServingError.declined(question.reason) }
                    unloadedOnce = true
                    for candidate in candidates {
                        guard await unloadVictim(candidate, for: request.engine) else {
                            throw ServingError.declined("\(candidate) is answering a request, so it wasn't unloaded.")
                        }
                    }
                }
                // Both checks run again, at the moment of loading.
            }
        }
    }

    /// Asks, holding the request up to 60 seconds. A timeout or a client that
    /// leaves gives up the question; a late click then starts nothing.
    private func ask(_ question: LoadQuestion) async throws -> LoadReply {
        let asker = self.asker
        let timeout = askTimeout
        // Whichever comes first: an answer, the time limit, or the client
        // leaving. The hold never outlasts the limit, even if an asker
        // ignores cancellation.
        let first = FirstOf<LoadReply?>()
        let asking = Task { first.settle(await asker.ask(question)) }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            first.settle(nil)
        }
        let reply = await withTaskCancellationHandler {
            await first.value()
        } onCancel: {
            first.settle(nil)
        }
        asking.cancel()
        timer.cancel()
        // Not awaited: taking a question down can't hold the request up.
        let id = question.id
        Task { await asker.withdraw(id) }
        try Task.checkCancellation()
        guard let reply else {
            throw ServingError.declined("No answer within \(timeout.components.seconds) seconds: \(question.reason)")
        }
        return reply
    }

    // MARK: Unloading

    /// From the menu, or the idle timer: waits for the lease, so an answer
    /// is never cut off.
    public func unload(_ modelID: String) async {
        // The lease is the one for the engine the model is on, checked again
        // once it's held: a model that wasn't resident when this was asked
        // (still being admitted) and loaded meanwhile must not be unloaded
        // under another engine's lease while it answers (M5 tests).
        guard let engine = ledger.entry(modelID)?.engine else { return }
        let lease: EngineLease = switch engine {
        case .optiq: optiqLease
        case .omlx: omlxLease
        case .apple: appleLease
        }
        guard let token = try? await lease.acquire(timeout: .seconds(120)) else { return }
        if ledger.entry(modelID)?.engine == engine { await unloadLocked(modelID) }
        await lease.release(token)
        publish()
    }

    /// From the menu: load a model now, through the gate.
    public func load(_ modelID: String) async {
        do {
            let session = try await acquire(modelID: modelID)
            await release(session)
        } catch {
            // `acquire` already recorded the error.
        }
    }

    /// Unloads a model the gate picked to make room. A model on the engine
    /// whose lease this request already holds is unloaded directly; one on
    /// another engine only if that engine's lease is free right now, and
    /// it's still idle (M5 review: never cut off another engine's answer).
    func unloadVictim(_ victim: String, for engine: EngineID) async -> Bool {
        guard let entry = ledger.entry(victim) else { return true }
        if entry.engine == engine {
            guard !entry.busy else { return false }
            await unloadLocked(victim)
            return true
        }
        let lease: EngineLease = switch entry.engine {
        case .optiq: optiqLease
        case .omlx: omlxLease
        case .apple: appleLease
        }
        guard let token = await lease.tryAcquire() else { return false }
        // Released here, before returning, not from a task of its own: a
        // second unload on the same engine, straight after, must find the
        // lease free (running check, 2026-11-16: the baseline was reported
        // busy right after EmbeddingGemma was unloaded).
        guard ledger.entry(victim)?.busy == false else {
            await lease.release(token)
            return false
        }
        if entry.engine == .apple {
            ledger.remove(victim)
            publish()
        } else {
            await unloadLocked(victim)
        }
        await lease.release(token)
        return true
    }

    private func unloadLocked(_ modelID: String) async {
        guard let entry = ledger.entry(modelID) else { return }
        idleTimers[modelID]?.cancel()
        idleTimers[modelID] = nil
        if entry.engine == .optiq { await optiq.stop() }
        if entry.engine == .omlx { await unloadFromOmlx(modelID) }
        ledger.remove(modelID)
        // oMLX stops when its last model unloads (plan §7).
        if entry.engine == .omlx, !ledger.entries.contains(where: { $0.engine == .omlx }) { await omlx?.stop() }
        publish()
    }

    /// Tests only: a resident model on an engine M3 doesn't run yet (oMLX,
    /// Apple's model), so check 1's unload paths can be reached. In M3 optiq
    /// is the only engine, and a swap is weighed as if the old model were
    /// gone, so nothing else can be over budget.
    /// Tests only: a shorter bound on waiting behind another cold load.
    func setColdLoadWaitLimitForTesting(_ limit: Duration) {
        coldLoadWaitLimit = limit
    }

    func seedResidentForTesting(_ entry: LedgerEntry) {
        ledger.add(entry)
        publish()
    }

    /// Engines always stop when mlx-bar quits.
    // MARK: Apple's model (M4)

    /// Takes Apple's lease and puts its 2.2 GB reservation through the same
    /// gate as every other engine. The reservation stays from first use
    /// until 30 seconds after the last (plan §6).
    public func acquireApple() async throws -> UInt64 {
        guard apple != nil else { throw fail(.unknownModel(Self.appleID)) }
        guard !stopping else { throw fail(.busy("mlx-bar is stopping its engines.")) }
        let token = try await appleLease.acquire(timeout: Self.leaseTimeout)
        do {
            appleRelease?.cancel()
            if ledger.entry(Self.appleID) == nil {
                let request = GateRequest(modelID: Self.appleID, engine: .apple, reservation: MemoryMath.appleReservation)
                try await admit(request, model: Self.appleID, fromClient: true)
                // Apple's model loads inside macOS; there's no engine to start,
                // so the cold load is over as soon as it's admitted.
                coldLoadInProgress = false
            }
            try Task.checkCancellation()
            ledger.update(Self.appleID) { $0.busy = true; $0.lastUsed = Date() }
            publish()
            return token
        } catch {
            await appleLease.release(token)
            if let e = error as? ServingError { throw fail(e) }
            throw error
        }
    }

    public func releaseApple(_ token: UInt64) async {
        ledger.update(Self.appleID) { $0.busy = false; $0.lastUsed = Date() }
        // After its first answer, Apple's model has allocated what it holds
        // (it's in macOS, not a process mlx-bar can measure): from then on
        // its reservation isn't "still to come" for check 2.
        if let entry = ledger.entry(Self.appleID) { ledger.measured[.apple] = entry.reservation }
        appleRelease?.cancel()
        appleRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30), clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.dropAppleReservation()
        }
        await appleLease.release(token)
        publish()
    }

    private func dropAppleReservation() {
        guard let entry = ledger.entry(Self.appleID), !entry.busy else { return }
        ledger.remove(Self.appleID)
        publish()
    }

    /// Both engines are stopped together, not one after the other (R21).
    /// Only what was counted before the stop is cleared: a load that slipped
    /// in meanwhile keeps its reservation, so it's never running uncounted
    /// (consultation 7).
    public func stopEverything() async {
        // No new admissions while stopping (peer re-check): a load that got
        // in during the awaits below would be cleared while still running.
        stops += 1
        defer { stops -= 1 }
        let stale = ledger.entries.map(\.modelID)
        let optiq = self.optiq, omlx = self.omlx
        async let optiqStopped: Void = optiq.stop()
        async let omlxStopped: Void = { if let omlx { await omlx.stop() } }()
        _ = await (optiqStopped, omlxStopped)
        for id in stale {
            idleTimers[id]?.cancel()
            idleTimers[id] = nil
            ledger.remove(id)
            omlxResident[id] = nil
        }
        publish()
    }

    func scheduleIdleUnload(_ modelID: String) {
        idleTimers[modelID]?.cancel()
        let minutes = settings.idleUnloadMinutes
        guard minutes > 0 else { return }
        // ContinuousClock keeps counting while the Mac sleeps (R17).
        idleTimers[modelID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60), clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.idleExpired(modelID)
        }
    }

    private func idleExpired(_ modelID: String) async {
        guard let entry = ledger.entry(modelID), !entry.busy else { return }
        await unload(modelID)
        notice("Unloaded \(modelID) after \(settings.idleUnloadMinutes) minutes without requests.")
    }

    // MARK: Measuring

    func measure(_ engine: EngineID) async {
        switch engine {
        case .optiq: if let f = await optiq.footprint() { ledger.measured[.optiq] = f }
        case .omlx: if let f = await omlx?.footprint() { ledger.measured[.omlx] = f }
        case .apple: break
        }
    }

    // MARK: Pressure (plan §5)

    /// At critical pressure, offer to unload the idle model.
    public func pressureChanged(to level: MemoryPressure) async {
        publish()
        guard level == .critical,
              let idle = ledger.entries.filter({ !$0.busy }).sorted(by: { $0.lastUsed < $1.lastUsed }).first else { return }
        let question = LoadQuestion(id: UUID(), modelID: idle.modelID, verdict: .pressureCritical,
                                    reason: "Memory pressure is critical. Unload \(idle.modelID) to free \(MemoryUnits.label(idle.reservation))?",
                                    unloadCandidates: [idle.modelID], fromClient: false)
        guard let reply = try? await ask(question), reply.answer == .unloadAndLoad else { return }
        await unload(idle.modelID)
    }
}

/// Settled once, by whichever caller comes first; later calls do nothing.
final class FirstOf<T: Sendable>: Sendable {
    private let state = Mutex<(value: T?, settled: Bool, waiters: [CheckedContinuation<T, Never>])>((nil, false, []))

    func settle(_ value: T) {
        let waiters = state.withLock { s -> [CheckedContinuation<T, Never>] in
            guard !s.settled else { return [] }
            s.settled = true
            s.value = value
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume(returning: value) }
    }

    func value() async -> T {
        await withCheckedContinuation { cont in
            let ready: T? = state.withLock { s in
                if s.settled { return s.value }
                s.waiters.append(cont)
                return nil
            }
            if let ready { cont.resume(returning: ready) }
        }
    }
}
