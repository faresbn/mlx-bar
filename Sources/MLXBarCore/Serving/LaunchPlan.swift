// SPDX-License-Identifier: Apache-2.0
//
// Turns (a model on disk + its overrides + what mlx-bar decided) into the
// arguments for `optiq serve`, with a plain reason for each flag.
//
// Fixed by mlx-bar (plan §5, M3), never overridable:
//   --host 127.0.0.1, a private port chosen free at each start
//   --single-model            one model per process; swaps restart optiq
//   --on-generation-death exit  a dead generation ends the process with
//                             status 3, which mlx-bar records and shows
//   --max-concurrent 1        one request at a time (the lease's rule too)
//   --max-context <cap>       the cap the model's reservation was sized for
// The engine key goes in OPTIQ_API_KEY, never here (plan §11, R2). Idle
// unloading is mlx-bar's own timer, so --idle-timeout is never passed.
//
// Derived from the model folder: --mtp when `mtp.safetensors` is there (in
// `optiq/` or at the root; optiq's own resolver checks both, sidecar_layout.py),
// --kv-config when `kv_config.json` is. Every flag name comes from
// OptiqServeFlags, the list M1's install check confirms against
// `optiq serve --help` (plan §11, R30).

import Foundation

public struct LaunchPlan: Equatable, Sendable {
    public let modelID: String
    public let modelPath: String
    public let arguments: [String]
    /// Why each flag is there, for the model's info sheet and diagnostics.
    public let rationale: [String]

    public init(modelID: String, modelPath: String, arguments: [String], rationale: [String]) {
        self.modelID = modelID
        self.modelPath = modelPath
        self.arguments = arguments
        self.rationale = rationale
    }

    /// The full command line, for display.
    public func commandLine(optiqPath: String) -> String {
        ([optiqPath] + arguments).map { $0.contains(" ") ? "'\($0)'" : $0 }.joined(separator: " ")
    }

    public static func make(
        for model: DiscoveredModel,
        override ov: ModelOverride = .empty,
        port: Int,
        contextCap: Int
    ) -> LaunchPlan {
        typealias F = OptiqServeFlags
        var args = [
            "serve",
            F.model, model.path.path,
            F.host, AppConfig.host,
            F.port, String(port),
            F.singleModel,
            F.onGenerationDeath, F.generationDeathExit,
            F.maxConcurrent, "1",
            F.maxContext, String(contextCap),
        ]
        var why = [
            "\(F.host) 127.0.0.1 on a private port: only mlx-bar talks to optiq, with a key made for this launch.",
            "\(F.singleModel): one model per optiq; asking for another restarts it.",
            "\(F.onGenerationDeath) exit: if generation dies, optiq exits with status 3, and mlx-bar shows it and reloads on the next request.",
            "\(F.maxConcurrent) 1: one request at a time.",
            "\(F.maxContext) \(contextCap): the context this model's memory reservation covers on this Mac.",
        ]

        // MTP speculative decoding. --drafter in extra arguments excludes it.
        let userForcedDrafter = (ov.extraArgs ?? []).contains("--drafter")
        if ov.mtp ?? model.hasMTP, !userForcedDrafter {
            if model.hasMTP {
                args.append(F.mtp)
                why.append(ov.mtp == true ? "\(F.mtp): on in this model's settings." : "\(F.mtp): the model has an MTP head.")
                if let depth = ov.mtpDepth, depth > 0 {
                    args += [F.mtpDepth, String(depth)]
                    why.append("\(F.mtpDepth) \(depth): set in this model's settings.")
                }
            } else if ov.mtp == true {
                why.append("\(F.mtp) was asked for, but the model has no MTP head, so it's left off.")
            }
        } else if model.hasMTP, ov.mtp == false {
            why.append("\(F.mtp) is available but switched off in this model's settings.")
        }

        // Per-layer mixed-precision KV cache.
        if ov.kvConfig ?? model.hasKVConfig, let kvPlan = model.kvPlan {
            args += [F.kvConfig, kvPlan.path.path]
            why.append(String(format: "\(F.kvConfig): %d layers, %.2f bits on average.", kvPlan.layerCount, kvPlan.averageBits))
        } else if model.hasKVConfig, ov.kvConfig == false {
            why.append("kv_config.json is there but switched off in this model's settings: 16-bit cache.")
        } else if !model.hasKVConfig {
            why.append("No kv_config.json: this model's cache is 16-bit.")
        }

        // MoE expert streaming, only for a model with experts. optiq 0.8.2
        // takes a value: auto, on or off (cli.py:2822).
        if let moe = model.moe {
            let mode: F.StreamExperts? = switch ov.streamExperts {
            case "always", "on": .on
            case "never", "off": .off
            default: nil
            }
            if let mode {
                args += [F.streamExperts, mode.rawValue]
                why.append(mode == .on
                    ? "\(F.streamExperts) on: \(moe.experts) experts stream from the SSD, saving memory at a large speed cost."
                    : "\(F.streamExperts) off: all \(moe.experts) experts stay in memory.")
            } else {
                why.append("\(moe.experts) experts: optiq decides whether to stream them.")
            }
        }

        if let scale = ov.contextScale, scale > 0, scale != 1.0 {
            let text = scale == scale.rounded() ? String(Int(scale)) : String(scale)
            args += [F.contextScale, text]
            why.append("\(F.contextScale) \(text): scales reported token usage.")
        }

        // Extra arguments can't undo what mlx-bar fixes above.
        let fixed: Set<String> = [F.model, F.host, F.port, F.singleModel, F.onGenerationDeath, F.maxConcurrent,
                                  F.maxContext, F.idleTimeout, "--api-key"]
        if let extra = ov.extraArgs, !extra.isEmpty {
            var kept: [String] = []
            var skipNext = false
            for arg in extra {
                if skipNext { skipNext = false; continue }
                let name = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
                if fixed.contains(name) {
                    // Its value goes too; --single-model takes none.
                    skipNext = !arg.contains("=") && name != F.singleModel
                    why.append("\(name) in extra arguments is ignored: mlx-bar sets it.")
                    continue
                }
                kept.append(arg)
            }
            if !kept.isEmpty {
                args += kept
                why.append("Extra arguments: \(kept.joined(separator: " "))")
            }
        }

        return LaunchPlan(modelID: model.id, modelPath: model.path.path, arguments: args, rationale: why)
    }
}
