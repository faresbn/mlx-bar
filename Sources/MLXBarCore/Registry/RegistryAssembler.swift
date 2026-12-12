// SPDX-License-Identifier: Apache-2.0
//
// Turns every source's scan into the list of models, once each:
//
// - **The same files reached by two paths** (a link, a linked folder, or the
//   same files on disk through hard links or a cache's shared blobs) are one
//   model with both locations.
// - **Separate copies** with the same config and the same weight sizes stay
//   two entries; the later one is marked "looks like a copy of" the first.
//   They aren't merged: different fine-tunes can match on both.
// - **Names that differ only in case** are flagged on both models (R22): the
//   Mac's disk treats `Qwen/X` and `qwen/x` as the same folder, and a client
//   can't tell them apart.
//
// Then each model gets its category (with your correction, if any), its code
// allowance (R3) and its engine binding.

import Foundation

struct RegistryChoices: Codable, Hashable, Sendable {
    /// Your category corrections, by model key.
    var categoryCorrections: [String: ModelCategory] = [:]
    /// Models whose code you allowed, with the code's fingerprint when you
    /// allowed it. A changed fingerprint means the allowance lapses.
    var codeAllowances: [String: String] = [:]
}

enum RegistryAssembler {
    struct Input: Sendable {
        /// In priority order: mlx-bar's own folder first.
        var scans: [SourceScan]
        var choices: RegistryChoices
        var serving: Set<EngineID>
    }

    static func assemble(_ input: Input) -> [RegistryModel] {
        let availableSources = Set(input.scans.filter { $0.status == .available }.map(\.id))

        // Group: same resolved path, or same set of real weight files.
        var groups: [[ScannedFolder]] = []
        var byKey: [ModelKey: Int] = [:]
        var byWeights: [[ModelFileID]: Int] = [:]
        for scan in input.scans {
            for folder in scan.folders.sorted(by: { $0.location.path < $1.location.path }) {
                let weights = folder.inspection.weightIDs
                if let i = byKey[folder.key] ?? (weights.isEmpty ? nil : byWeights[weights]) {
                    groups[i].append(folder)
                    byKey[folder.key] = i
                } else {
                    groups.append([folder])
                    byKey[folder.key] = groups.count - 1
                    if !weights.isEmpty { byWeights[weights] = groups.count - 1 }
                }
            }
        }

        // Copies: same config bytes and same weight sizes, different files.
        var firstBySignature: [String: (ModelKey, String)] = [:]
        var copyOf: [ModelKey: ModelCopyHint] = [:]
        for group in groups {
            let lead = group[0]
            guard lead.inspection.health.isReady, let config = lead.inspection.configHash,
                  !lead.inspection.weightSizes.isEmpty else { continue }
            let signature = config + "|" + lead.inspection.weightSizes.map(String.init).joined(separator: ",")
            if let first = firstBySignature[signature] {
                copyOf[lead.key] = ModelCopyHint(key: first.0, clientID: first.1)
            } else {
                firstBySignature[signature] = (lead.key, lead.clientID)
            }
        }

        // Name collisions among ready models: exact (the earlier one wins,
        // the later is shadowed) and case-only (both flagged, R22).
        var byFoldedID: [String: [(ModelKey, String)]] = [:]
        var firstByID: [String: ModelCopyHint] = [:]
        var shadowed: [ModelKey: ModelCopyHint] = [:]
        for group in groups where group[0].inspection.health.isReady {
            let lead = group[0]
            byFoldedID[lead.clientID.lowercased(), default: []].append((lead.key, lead.clientID))
            if let first = firstByID[lead.clientID] {
                shadowed[lead.key] = first
            } else {
                firstByID[lead.clientID] = ModelCopyHint(key: lead.key, clientID: lead.clientID)
            }
        }

        var models: [RegistryModel] = []
        for group in groups {
            let lead = group[0]
            let inspection = lead.inspection
            // Only a usable folder is classified; the rest are what their
            // flag says.
            let detected = inspection.health.isReady
                ? ModelCategorizer.classify(inspection.inputs)
                : ModelClassification(
                    category: .unknown, confidence: .guess,
                    reason: "Not read: \(inspection.health.label.lowercased()).", vision: false, audioInput: false
                )
            var classification = detected
            if let corrected = input.choices.categoryCorrections[lead.key.path], corrected != detected.category {
                classification = ModelClassification(
                    category: corrected, confidence: .corrected,
                    reason: "You set this; mlx-bar's own read was \(detected.category.displayName.lowercased()).",
                    vision: detected.vision, audioInput: detected.audioInput
                )
            }
            let codeAllowed = inspection.code.map { input.choices.codeAllowances[lead.key.path] == $0.fingerprint } ?? false
            let conflicts = (byFoldedID[lead.clientID.lowercased()] ?? [])
                .filter { $0.1 != lead.clientID }.map(\.0)
            let binding = ModelEngineBinder.bind(
                health: inspection.health, category: classification.category,
                isOptiQ: inspection.inputs.isOptiQ || inspection.facts?.isOptiQ == true,
                serving: input.serving
            )

            models.append(RegistryModel(
                key: lead.key,
                clientID: lead.clientID,
                publisher: lead.publisher,
                name: lead.name,
                locations: group.map(\.location),
                health: inspection.health,
                classification: classification,
                detectedClassification: detected,
                sizeBytes: inspection.sizeBytes,
                code: inspection.code,
                codeAllowed: codeAllowed,
                binding: binding,
                looksLikeCopyOf: copyOf[lead.key],
                idConflicts: conflicts,
                shadowedBy: shadowed[lead.key],
                isAvailable: group.contains { availableSources.contains($0.location.sourceID) },
                facts: inspection.health.isReady ? inspection.facts : nil
            ))
        }
        return models.sorted {
            let a = $0.clientID.lowercased(), b = $1.clientID.lowercased()
            return a == b ? $0.key < $1.key : a < b
        }
    }
}
