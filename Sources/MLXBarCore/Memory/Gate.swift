// SPDX-License-Identifier: Apache-2.0
//
// The memory gate's decisions (plan §5), as pure functions.
//
// Check 1, mlx-bar's commitments: the new reservation plus everything already
//   counted must fit the budget. Over it, the only offer is "unload X and
//   load", because the budget is the GPU's limit.
// Check 2, the rest of the Mac: what it can spare must cover the new
//   reservation plus what's still to come from reservations already granted,
//   and pressure must be normal. "Load anyway" overrides the free-memory part;
//   nothing overrides critical pressure.
// One cold load at a time, across all engines.
//
// An optiq swap is weighed as if the old model were already gone, because
// asking for another model on optiq means replacing it.

import Foundation

public enum MemoryPressure: Int, Sendable, Codable {
    // XNU's kern.memorystatus_vm_pressure_level values.
    case normal = 1
    case warning = 2
    case critical = 4
}

public struct GateRequest: Sendable, Equatable {
    public var modelID: String
    public var engine: EngineID
    public var reservation: Int64
    /// Models this load replaces (an optiq swap), weighed as already gone.
    public var replacing: Set<String>

    public init(modelID: String, engine: EngineID, reservation: Int64, replacing: Set<String> = []) {
        self.modelID = modelID
        self.engine = engine
        self.reservation = reservation
        self.replacing = replacing
    }
}

public struct SystemConditions: Sendable, Equatable {
    /// What the Mac can spare right now, by the figure M3's measurement chose.
    public var spareBytes: Int64
    public var pressure: MemoryPressure

    public init(spareBytes: Int64, pressure: MemoryPressure) {
        self.spareBytes = spareBytes
        self.pressure = pressure
    }
}

public enum GateVerdict: Sendable, Equatable {
    case admit
    /// Check 1 failed. `unloadable` is the fewest idle models, least recently
    /// used first, whose unloading together makes room; empty when unloading
    /// every idle model wouldn't (running check, 2026-11-16: offering one
    /// model that couldn't make room unloaded it for nothing).
    case overBudget(shortfall: Int64, unloadable: [String])
    /// Check 2's free memory failed.
    case otherApps(needed: Int64, spare: Int64)
    case pressureWarning
    /// Nothing overrides critical pressure.
    case pressureCritical
    /// Another cold load is still in progress; wait for it.
    case coldLoadInProgress
}

public enum Gate {
    public static func evaluate(
        _ request: GateRequest,
        ledger: Ledger,
        budget: Int64,
        system: SystemConditions,
        coldLoadInProgress: Bool,
        loadAnyway: Bool = false
    ) -> GateVerdict {
        if coldLoadInProgress { return .coldLoadInProgress }
        if system.pressure == .critical { return .pressureCritical }

        // Check 1.
        let excluded = request.replacing.union([request.modelID])
        var afterLedger = ledger
        for id in excluded { afterLedger.remove(id) }
        let engineAlreadyCounted = afterLedger.entries.contains { $0.engine == request.engine }
        let newCost = request.reservation + (engineAlreadyCounted ? 0 : ledger.overhead(for: request.engine))
        let committed = ledger.totalCounted(excluding: excluded) + newCost
        if committed > budget {
            let idle = afterLedger.entries
                .filter { !$0.busy }
                .sorted { $0.lastUsed < $1.lastUsed }
                .map(\.modelID)
            var chosen: [String] = []
            var makesRoom: [String] = []
            for id in idle {
                chosen.append(id)
                var after = afterLedger
                for c in chosen { after.remove(c) }
                let engineLeft = after.entries.contains { $0.engine == request.engine }
                let cost = request.reservation + (engineLeft ? 0 : ledger.overhead(for: request.engine))
                if ledger.totalCounted(excluding: excluded.union(chosen)) + cost <= budget {
                    makesRoom = chosen
                    break
                }
            }
            return .overBudget(shortfall: committed - budget, unloadable: makesRoom)
        }

        if loadAnyway { return .admit }

        // Check 2.
        if system.pressure == .warning { return .pressureWarning }
        let needed = newCost + ledger.stillToCome(excluding: excluded)
        // A swap frees the memory the replaced engine holds now, so that
        // counts as spare: an engine whose every model is being replaced
        // gives back its measured footprint.
        let reclaimed = EngineID.allCases.reduce(Int64(0)) { sum, engine in
            let entries = ledger.entries.filter { $0.engine == engine }
            guard !entries.isEmpty, entries.allSatisfy({ excluded.contains($0.modelID) }) else { return sum }
            return sum + (ledger.measured[engine] ?? 0)
        }
        let spare = system.spareBytes + reclaimed
        if needed > spare { return .otherApps(needed: needed, spare: spare) }
        return .admit
    }
}

// MARK: - What to do with a verdict

public enum GateAction: Sendable, Equatable {
    case load
    /// Ask the user. Offers depend on the verdict (plan §5).
    case ask(GateVerdict)
    /// "Don't ask again" over budget: unload these idle models, with a
    /// notice, then run both checks again.
    case unloadThenRecheck([String])
    /// "Don't ask again" for other apps: load anyway, with a notice.
    case loadAnywayWithNotice
    case wait
    case fail(String)
}

public enum GatePolicy {
    public static func action(for verdict: GateVerdict, askBeforeLoading: Bool) -> GateAction {
        switch verdict {
        case .admit:
            return .load
        case .coldLoadInProgress:
            return .wait
        case .pressureCritical:
            return .fail("Memory pressure is critical, so mlx-bar won't load anything now. Close some apps and try again.")
        case .overBudget(let shortfall, let unloadable):
            if askBeforeLoading { return .ask(verdict) }
            guard !unloadable.isEmpty else {
                return .fail("Over mlx-bar's memory budget by \(MemoryUnits.label(shortfall)), and unloading the idle models wouldn't make room.")
            }
            return .unloadThenRecheck(unloadable)
        case .otherApps, .pressureWarning:
            return askBeforeLoading ? .ask(verdict) : .loadAnywayWithNotice
        }
    }

    /// The plain reason shown in the panel and in a declined request's 503.
    public static func reason(_ verdict: GateVerdict, model: String) -> String {
        switch verdict {
        case .admit: return "\(model) fits."
        case .coldLoadInProgress: return "Another model is loading."
        case .pressureCritical: return "Memory pressure is critical."
        case .pressureWarning: return "Memory pressure is high, so \(model) would push other apps into swap."
        case .overBudget(let shortfall, _):
            return "Loading \(model) would go over mlx-bar's memory budget by \(MemoryUnits.label(shortfall))."
        case .otherApps(let needed, let spare):
            return "Other apps are using memory: \(model) needs \(MemoryUnits.label(needed)), and the Mac can spare \(MemoryUnits.label(spare))."
        }
    }
}
