// SPDX-License-Identifier: Apache-2.0
//
// Loading and unloading on oMLX (plan §7, M5), with oMLX's lease held.
//
// No loading or unloading without mlx-bar, in this order:
//   1. oMLX starts with every pin cleared (OmlxEngine.ensureRunning)
//   2. for each load: the gate; the memory ceiling (oMLX's `custom` tier,
//      mlx-bar's budget minus the other engines' commitments, written
//      before oMLX starts, where failing refuses the load, then kept up to
//      date while it runs, omlxCeiling below); pin the model and confirm the
//      pin took; set a chat model's context cap and read it back; load
//   3. a load that fails or is cancelled has its pin cleared and its
//      reservation released
// Unloading never cuts off an answer: the lease is held for every oMLX
// request, so taking it means none is running (oMLX's own unload aborts
// running requests, admin/routes.py:2643–2652). The reservation is held
// until oMLX's status shows the model gone.

import Foundation

extension ServingCore {
    /// A model's reservation on oMLX. Embedding models keep no growing cache,
    /// but a full batch of 500 inputs still needs room while it runs: their
    /// weights, plus the peak measured once (1 GB until then), plus 10%.
    func embeddingReservation(_ m: ServableModel) -> Int64 {
        let peak = embeddingPeaks[m.id] ?? 1_000_000_000
        return ModelMemorySpec.saturatingBytes((Double(m.sizeBytes) + Double(peak)) * (1 + MemoryMath.margin))
    }

    func ensureLoadedOmlx(_ m: ServableModel, fromClient: Bool) async throws {
        guard let omlx, m.omlxID != nil else { throw ServingError.engineFailed("oMLX isn't available.") }

        // oMLX may have stopped on its own (a crash): its models leave the
        // ledger, and the next load starts it again.
        if !(await omlx.isRunning) {
            for e in ledger.entries where e.engine == .omlx { ledger.remove(e.modelID); omlxResident[e.modelID] = nil }
        }
        if ledger.entry(m.id) != nil, omlxResident[m.id] != nil, await omlx.isRunning { return }
        try await unloadFromOtherEngine(m, for: .omlx)

        let budget = budgetFor(settings.reserveGB).bytes
        let reservation: Int64
        var cap: Int?
        if m.category == .embedding {
            reservation = embeddingReservation(m)
            guard reservation + ledger.overhead(for: .omlx) <= budget else {
                throw ServingError.tooBig(model: m.id, needed: reservation, budget: budget)
            }
        } else {
            switch contextCap(for: m, budget: budget) {
            case .fits(let tokens, let r): reservation = r; cap = tokens
            case .tooBig(let needed, let b): throw ServingError.tooBig(model: m.id, needed: needed, budget: b)
            }
        }

        try await admit(GateRequest(modelID: m.id, engine: .omlx, reservation: reservation), model: m.id, fromClient: fromClient)
        defer { coldLoadInProgress = false; snapshotValue.loading = nil; publish() }
        snapshotValue.loading = m.id
        publish()

        var omlxID: String?
        var pinAttempted = false
        var loadAttempted = false
        do {
            // Changing folders restarts oMLX, which unloads everything in it.
            // With the lease held no answer is running, so the models it
            // held leave the ledger, and you're told (plan §7).
            let folders = await omlxFolders()
            if await omlx.isRunning, await omlx.folders != folders {
                let dropped = ledger.entries.filter { $0.engine == .omlx && $0.modelID != m.id }.map(\.modelID)
                for id in dropped { ledger.remove(id); omlxResident[id] = nil }
                if !dropped.isEmpty { notice("Your model folders changed, so oMLX restarted and unloaded \(dropped.joined(separator: ", ")).") }
            }
            // The ceiling goes into oMLX's settings before it starts, then
            // follows the other engines while it runs (omlxCeiling below).
            try await omlx.ensureRunning(folders, ceilingBytes: omlxCeiling())
            omlxCeilingMayHaveMoved()   // anything that changed while it started
            try await checkFolders(omlx)

            // oMLX's name for this model is found by its folder, so it's
            // exactly the folder mlx-bar vetted (its code check, R3), never
            // another one that shares the name.
            guard let found = try await omlx.id(forFolder: m.facts.path) else {
                throw OmlxEngineError.foldersMismatch("oMLX doesn't list \(m.facts.path.path); another folder may share its name")
            }
            omlxID = found

            pinAttempted = true
            try await omlx.pin(found, true)
            if let cap {
                try await omlx.setContextCap(found, cap)
                caps[m.id] = cap
                enforcedCaps[m.id] = cap
            }
            // After oMLX's start and the pin, just before the load itself
            // (R3; peer re-check).
            try await confirmStillLoadable(m)
            loadAttempted = true
            try await omlx.load(found)
            try Task.checkCancellation()
            omlxResident[m.id] = found
        } catch {
            // Cleanup runs in a task of its own: inside a cancelled task,
            // URLSession would cancel it before it was sent. Every uncertain
            // outcome is undone (unpin, unload); if that can't be confirmed,
            // oMLX is stopped and its models leave the ledger, so nothing
            // stays in oMLX that mlx-bar doesn't count (M5 review).
            let cancelled = error is CancellationError || Task.isCancelled
            let cleaned: Bool = await Task {
                guard let id = omlxID else { return true }
                var ok = true
                if pinAttempted { do { try await omlx.pin(id, false) } catch { ok = false } }
                if loadAttempted { do { try await omlx.unload(id) } catch { ok = false } }
                return ok
            }.value
            ledger.remove(m.id)
            omlxResident[m.id] = nil
            let othersLeft = ledger.entries.contains { $0.engine == .omlx }
            if !cleaned || !othersLeft {
                await omlx.stop()
                for e in ledger.entries where e.engine == .omlx { ledger.remove(e.modelID); omlxResident[e.modelID] = nil }
                if !cleaned, othersLeft { notice("oMLX couldn't undo a failed load cleanly, so mlx-bar stopped it.") }
            }
            if cancelled { throw CancellationError() }
            if let refused = error as? ServingError { throw refused }
            throw ServingError.engineFailed(String(describing: error))
        }
        await measure(.omlx)
    }

    /// After each start: the folders oMLX actually reads must be exactly the
    /// ones mlx-bar gave it, and every model it lists must come from one of
    /// them, with a folder. A mismatch stops oMLX and is reported (plan §7).
    func checkFolders(_ omlx: OmlxEngine) async throws {
        guard let folders = await omlx.folders else { return }
        func canonical(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        // oMLX lists a connected Hugging Face cache among its effective
        // folders when its cache switch is on (settings.py:1541), so the
        // cache counts as given.
        let given = Set((folders.modelDirs + [folders.hfCache].compactMap { $0 }).map { canonical($0.path) })
        let effective = Set(try await omlx.effectiveModelDirs().map(canonical))
        guard effective.isSubset(of: given) else {
            await omlx.stop()
            throw OmlxEngineError.foldersMismatch("oMLX reads \(effective.subtracting(given).sorted().joined(separator: ", "))")
        }
        let allowed = Array(given)
        for model in try await omlx.status() {
            guard let path = model.sourcePath ?? model.modelPath else {
                await omlx.stop()
                throw OmlxEngineError.foldersMismatch("oMLX reports no folder for \(model.id)")
            }
            let real = canonical(path)
            if !allowed.contains(where: { real == $0 || real.hasPrefix($0 + "/") }) {
                await omlx.stop()
                throw OmlxEngineError.foldersMismatch("\(model.id) comes from \(path)")
            }
        }
    }

    /// Unpin, unload, and wait until oMLX shows the model gone, by the name
    /// recorded when it loaded (not today's registry, which may have
    /// changed). Called with oMLX's lease held, so no request is running.
    /// If it can't be confirmed, oMLX is stopped.
    func unloadFromOmlx(_ modelID: String) async {
        guard let omlx else { return }
        guard let omlxID = omlxResident[modelID] else {
            await omlx.stop()
            for e in ledger.entries where e.engine == .omlx && e.modelID != modelID { ledger.remove(e.modelID); omlxResident[e.modelID] = nil }
            return
        }
        omlxResident[modelID] = nil
        do {
            try await omlx.pin(omlxID, false)
            try await omlx.unload(omlxID)
        } catch {
            notice("oMLX didn't unload \(modelID) cleanly, so mlx-bar stopped oMLX.")
            await omlx.stop()
            for e in ledger.entries where e.engine == .omlx && e.modelID != modelID { ledger.remove(e.modelID); omlxResident[e.modelID] = nil }
        }
    }

    /// An embedding model's peak working memory for a full batch: oMLX's
    /// lifetime peak footprint (the kernel's record) minus its footprint just
    /// before the batch, measured when it's the only model in oMLX and only
    /// on a full batch of 500 inputs (plan §7), so a small request never
    /// lowers it. A later sample would miss it (MLX frees its buffers), and
    /// the weights can't be read off the footprint (macOS counts only part
    /// of a memory-mapped file). Stored; a resident model's reservation grows
    /// when a larger peak is found (M5 review).
    func notePeakIfAlone(_ modelID: String, before: Int64?, inputs: Int?) async {
        guard let inputs, inputs >= FrontDoorLimits.fullEmbeddingBatch else { return }
        let omlxEntries = ledger.entries.filter { $0.engine == .omlx }
        guard omlxEntries.count == 1, omlxEntries[0].modelID == modelID, let before,
              let m = await models().first(where: { $0.id == modelID }), m.category == .embedding,
              let after = await omlx?.peakFootprint() else { return }
        let peak = max(0, after - before)
        guard peak > (embeddingPeaks[modelID] ?? 0) else { return }
        embeddingPeaks[modelID] = peak
        if let data = try? JSONEncoder().encode(embeddingPeaks) {
            try? data.write(to: peaksURL, options: .atomic)
        }
        let grown = embeddingReservation(m)
        ledger.update(modelID) { $0.reservation = max($0.reservation, grown) }
    }
}

/// Shared by the front door and the core.
public enum FrontDoorLimits {
    /// AnythingLLM's batch size, and the most one request may carry.
    public static let fullEmbeddingBatch = 500
}

// MARK: oMLX's memory ceiling (plan §7)

extension ServingCore {
    /// What oMLX may use: mlx-bar's budget minus what optiq and Apple's
    /// model count for now. mlx-bar's gate stays the real limit; this keeps
    /// oMLX's own guard from letting a model grow into the others' share.
    func omlxCeiling() -> Int64 {
        budgetFor(settings.reserveGB).bytes - ledger.counted(.optiq) - ledger.counted(.apple)
    }

    /// Starts the ceiling sync unless one is already running; a running
    /// one re-checks before it finishes, so no change is missed.
    func omlxCeilingMayHaveMoved() {
        guard let omlx, ceilingSync == nil else { return }
        ceilingSync = Task { await self.syncOmlxCeiling(omlx) }
    }

    private func syncOmlxCeiling(_ omlx: OmlxEngine) async {
        while true {
            let target = omlxCeiling()
            do {
                try await omlx.setCeiling(bytes: target)
            } catch {
                // The gate still holds every load to the budget; the failure
                // shows in Diagnostics, and the next change tries again.
                await omlx.note("couldn't update the memory ceiling: \(error)")
                break
            }
            // No await between this check and clearing the task, so a change
            // made while the call was out is either seen here or starts a
            // new sync.
            if omlxCeiling() == target { break }
        }
        ceilingSync = nil
    }

    /// Waits until oMLX's ceiling is up to date (tests).
    func ceilingSyncSettled() async {
        while let sync = ceilingSync { await sync.value }
    }
}
