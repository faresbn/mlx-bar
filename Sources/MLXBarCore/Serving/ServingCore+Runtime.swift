// SPDX-License-Identifier: Apache-2.0
//
// Repair, Roll Back and updates swap an engine's folder (plan §3). The
// engine is drained first: its lease is taken, so the answer running now
// finishes; then it's stopped, and the lease is held until the swap is done,
// so no request starts on the old folder. The next request starts it from
// the new one (consultation 7: the app used to swap under a running engine).

import Foundation

extension ServingCore {
    /// Drains and stops `engine`, holding its lease until `resumeAfterSwap`.
    /// If the lease can't be had (an answer still running after the lease
    /// wait, or the repair was cancelled), nothing is stopped and the swap
    /// is refused: the engine is never swapped while a request can reach it
    /// (peer re-check). Returns whether it was running.
    func drainAndStop(_ engine: EngineID) async throws -> Bool {
        let lease: EngineLease
        switch engine {
        case .optiq: lease = optiqLease
        case .omlx: lease = omlxLease
        case .apple: return false
        }
        do {
            heldForSwap[engine] = try await lease.acquire(timeout: Self.leaseTimeout)
        } catch {
            throw EngineInstallError.inUse(engine, "it's still answering a request")
        }
        let wasRunning: Bool
        switch engine {
        case .optiq:
            wasRunning = await optiq.isRunning
            await optiq.stop()
        case .omlx:
            wasRunning = await omlx?.isRunning ?? false
            await omlx?.stop()
        case .apple:
            wasRunning = false
        }
        for e in ledger.entries where e.engine == engine {
            idleTimers[e.modelID]?.cancel()
            idleTimers[e.modelID] = nil
            ledger.remove(e.modelID)
            omlxResident[e.modelID] = nil
        }
        if wasRunning { notice("Stopped \(engine.rawValue) to change its install; the next request starts it again.") }
        publish()
        return wasRunning
    }

    /// Lets requests reach `engine` again after its folder was swapped.
    func resumeAfterSwap(_ engine: EngineID) async {
        guard let token = heldForSwap.removeValue(forKey: engine) else { return }
        await (engine == .omlx ? omlxLease : optiqLease).release(token)
    }
}

/// What the engine manager uses to drain the serving core around a swap.
/// optiq's folder is also used by downloads (`hf` runs from it), so it isn't
/// swapped while one runs.
public struct ServingRuntimeControl: EngineRuntimeControl {
    let core: ServingCore
    let downloadsRunning: @Sendable () async -> Bool

    public init(core: ServingCore, downloadsRunning: @escaping @Sendable () async -> Bool) {
        self.core = core
        self.downloadsRunning = downloadsRunning
    }

    public func drainAndStop(_ engine: EngineID) async throws -> Bool { try await core.drainAndStop(engine) }
    public func resume(_ engine: EngineID, wasRunning: Bool) async { await core.resumeAfterSwap(engine) }
    public func inUse(_ engine: EngineID) async -> String? {
        guard engine == .optiq else { return nil }
        return await downloadsRunning() ? "a model is downloading" : nil
    }
}
