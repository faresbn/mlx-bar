// SPDX-License-Identifier: Apache-2.0
//
// The memory ledger (research §7, plan §5).
//
// - The budget is min(GPU working-set limit, RAM − reserve).
// - Each model gets a reservation, held until it unloads, so its future
//   prompts stay covered after the memory is allocated.
// - Each engine counts as the larger of (its reservations plus its overhead)
//   and its measured footprint. Apple's model counts its 2.2 GB reservation.
//
// Pure value types: the gate's actor owns one Ledger and is the only writer.

import Foundation

public enum MemoryUnits {
    public static let gb: Int64 = 1_000_000_000

    /// Decimal GB with one decimal place, labelled, for display.
    public static func label(_ bytes: Int64) -> String {
        String(format: "%.1f GB", Double(bytes) / Double(gb))
    }
}

// MARK: - The budget

public struct MemoryBudget: Sendable, Equatable {
    public var gpuWorkingSetLimit: Int64
    public var physicalMemory: Int64
    public var reserve: Int64

    public init(gpuWorkingSetLimit: Int64, physicalMemory: Int64, reserve: Int64) {
        self.gpuWorkingSetLimit = gpuWorkingSetLimit
        self.physicalMemory = physicalMemory
        self.reserve = reserve
    }

    public var bytes: Int64 { max(0, min(gpuWorkingSetLimit, physicalMemory - reserve)) }
}

// MARK: - Context caps

public enum ContextCap: Sendable, Equatable {
    /// The largest context that fits the whole budget with this model alone.
    case fits(tokens: Int, reservation: Int64)
    /// Doesn't fit even alone at the smallest useful context.
    case tooBig(needed: Int64, budget: Int64)
}

public enum MemoryMath {
    public static let margin = 0.10
    /// The cap goes no higher than this, nor the model's own limit (plan §5).
    /// 64K (Fares, 2026-11-16): measured on a 16 GB Mac, the everyday 4B with
    /// EmbeddingGemma beside it processes a 63K prompt without swapping, and
    /// a 120K one pushes the Mac into swap. It was 32K to start.
    public static let contextCeiling = 65_536
    /// Below this a model isn't useful for chat.
    public static let minimumUsefulContext = 4_096
    /// Each engine's own overhead until it's measured (plan §5).
    public static let defaultEngineOverhead: Int64 = 500_000_000
    /// Apple's model while warm (research §8).
    public static let appleReservation: Int64 = 2_200_000_000

    /// Queries per prompt-processing chunk: optiq serves through mlx-lm's
    /// default of 512; oMLX's scheduler uses 2,048 (scheduler.py:1923).
    public static func prefillStep(_ engine: EngineID) -> Int { engine == .omlx ? 2_048 : 512 }

    /// What processing a prompt costs per token of context while it runs:
    /// each chunk of queries is scored against the whole context, one layer
    /// at a time, at 32 bits (heads × chunk × 4 bytes). The model and its
    /// stored context don't show it, and at long contexts it's the biggest
    /// term: on 2026-11-16 the 4B-OptiQ at 120K tokens peaked at 11.7 GB
    /// against 5.4 GB of weights and cache, about 24 KB per token over 63K–
    /// 120K; this counts 32 KB for it (16 heads × 512).
    public static func prefillBytesPerToken(_ spec: ModelMemorySpec, engine: EngineID) -> Int64 {
        Int64(spec.attentionHeads) * Int64(prefillStep(engine)) * 4
    }

    /// Weights + cache at `context` + fixed cache + what processing a prompt
    /// of that length costs while it runs, plus 10%.
    public static func reservation(_ spec: ModelMemorySpec, context: Int, engine: EngineID = .optiq) -> Int64 {
        let perToken = Double(spec.cacheBytesPerToken) + Double(prefillBytesPerToken(spec, engine: engine))
        let raw = Double(spec.weightBytes) + Double(spec.fixedCacheBytes) + perToken * Double(context)
        return ModelMemorySpec.saturatingBytes(raw * (1 + margin))
    }

    /// The context cap, fixed per model on each Mac. It never shrinks because
    /// other models are loaded: AnythingLLM caches each model's
    /// `max_model_len`, so a moving cap would leave it sending prompts the
    /// engine rejects. It changes only when the budget does.
    public static func contextCap(
        _ spec: ModelMemorySpec,
        budget: Int64,
        engineOverhead: Int64 = defaultEngineOverhead,
        engine: EngineID = .optiq
    ) -> ContextCap {
        let ceiling = max(1, min(contextCeiling, spec.nativeContext ?? contextCeiling))
        let available = budget - engineOverhead
        let perToken = spec.cacheBytesPerToken + prefillBytesPerToken(spec, engine: engine)
        let smallest = reservation(spec, context: min(minimumUsefulContext, ceiling), engine: engine)
        guard smallest <= available else {
            return .tooBig(needed: smallest + engineOverhead, budget: budget)
        }
        var tokens = ceiling
        if perToken > 0 {
            // Largest context whose reservation fits: solve, then step down to
            // a multiple of 256 and re-check, so rounding never overshoots.
            let usable = Double(available) / (1 + margin) - Double(spec.weightBytes) - Double(spec.fixedCacheBytes)
            let fit = usable / Double(perToken)
            tokens = fit.isFinite ? Int(min(max(fit, 0), Double(ceiling))) : 0
            tokens -= tokens % 256
            while tokens > 0, reservation(spec, context: tokens, engine: engine) > available { tokens -= 256 }
        }
        tokens = max(tokens, min(minimumUsefulContext, ceiling))
        return .fits(tokens: tokens, reservation: reservation(spec, context: tokens, engine: engine))
    }
}

// MARK: - The ledger

public struct LedgerEntry: Sendable, Equatable {
    public var modelID: String
    public var engine: EngineID
    public var reservation: Int64
    public var lastUsed: Date
    /// True while a request is running on it. Busy models are never offered
    /// for unloading.
    public var busy: Bool

    public init(modelID: String, engine: EngineID, reservation: Int64, lastUsed: Date = Date(), busy: Bool = false) {
        self.modelID = modelID
        self.engine = engine
        self.reservation = reservation
        self.lastUsed = lastUsed
        self.busy = busy
    }
}

public struct Ledger: Sendable, Equatable {
    public private(set) var entries: [LedgerEntry] = []
    /// Each engine's overhead, measured once per engine version.
    public var overhead: [EngineID: Int64] = [:]
    /// Each engine's last measured physical footprint.
    public var measured: [EngineID: Int64] = [:]

    public init() {}

    public func entry(_ modelID: String) -> LedgerEntry? { entries.first { $0.modelID == modelID } }

    public mutating func add(_ entry: LedgerEntry) {
        entries.removeAll { $0.modelID == entry.modelID }
        entries.append(entry)
    }

    public mutating func remove(_ modelID: String) {
        let engine = entry(modelID)?.engine
        entries.removeAll { $0.modelID == modelID }
        // An engine with no models left is stopped; its measurement goes.
        if let engine, !entries.contains(where: { $0.engine == engine }) { measured[engine] = nil }
    }

    public mutating func update(_ modelID: String, _ change: (inout LedgerEntry) -> Void) {
        guard let i = entries.firstIndex(where: { $0.modelID == modelID }) else { return }
        change(&entries[i])
    }

    public func overhead(for engine: EngineID) -> Int64 {
        engine == .apple ? 0 : (overhead[engine] ?? MemoryMath.defaultEngineOverhead)
    }

    func reservations(for engine: EngineID, excluding: Set<String> = []) -> Int64 {
        entries.filter { $0.engine == engine && !excluding.contains($0.modelID) }.reduce(0) { $0 + $1.reservation }
    }

    /// What an engine counts as: the larger of its reservations plus overhead
    /// and its measured footprint. An engine with no models counts as 0.
    public func counted(_ engine: EngineID, excluding: Set<String> = []) -> Int64 {
        let models = reservations(for: engine, excluding: excluding)
        let hasModels = entries.contains { $0.engine == engine && !excluding.contains($0.modelID) }
        guard hasModels else { return 0 }
        let committed = models + overhead(for: engine)
        // A measurement taken with an excluded model still loaded on this
        // engine isn't evidence about what's left, so it's ignored then. An
        // excluded id that isn't on this engine (the model being admitted)
        // doesn't affect it.
        let excludesOwnModel = entries.contains { $0.engine == engine && excluding.contains($0.modelID) }
        guard !excludesOwnModel, let m = measured[engine] else { return committed }
        return max(committed, m)
    }

    public func totalCounted(excluding: Set<String> = []) -> Int64 {
        EngineID.allCases.reduce(0) { $0 + counted($1, excluding: excluding) }
    }

    /// Memory already promised but not yet allocated: each engine's
    /// commitment minus what it has measured, so nothing is counted twice.
    public func stillToCome(excluding: Set<String> = []) -> Int64 {
        EngineID.allCases.reduce(0) { sum, engine in
            let hasModels = entries.contains { $0.engine == engine && !excluding.contains($0.modelID) }
            guard hasModels else { return sum }
            let committed = reservations(for: engine, excluding: excluding) + overhead(for: engine)
            // Apple's model too: until its first answer it hasn't allocated,
            // so its reservation is still to come (M5 review).
            let have = measured[engine] ?? 0
            return sum + max(0, committed - have)
        }
    }
}
