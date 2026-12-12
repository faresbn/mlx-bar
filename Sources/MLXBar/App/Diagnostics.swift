// SPDX-License-Identifier: Apache-2.0
//
// Two read-only reports:
//   - `mlx-bar --probe`: what the app sees, printed from a terminal, without
//     touching the menu bar or any process.
//   - "Copy Diagnostics" in the menu (plan §11): versions, engine states,
//     what's loaded, recent errors and recent log lines. Never a prompt,
//     never a key (R2, R9): keys are scrubbed, and only mlx-bar's own
//     request log (which holds no text) and optiq's status lines go in.

import Foundation
import MLXBarCore

enum Diagnostics {
    // MARK: --probe

    static func run() {
        let config = AppConfigStore.load()
        section("Configuration")
        line("data folder", AppPaths.abbreviateTilde(AppPaths.baseDir.path))
        line("front door", config.baseURL)
        line("model sources", ([AppPaths.modelsDir] + config.modelSources.map(\.url))
             .map { AppPaths.abbreviateTilde($0.path) }.joined(separator: ", "))
        line("spare figure", config.spareFigure.rawValue)
        line("optiq", EngineLocator.optiqExecutable().map { AppPaths.abbreviateTilde($0.path) } ?? "not installed")

        section("Memory")
        let s = SystemMemory.sample()
        let budget = SystemMemory.budget(reserveGB: config.memoryReserveGB)
        line("budget", "\(MemoryUnits.label(budget.bytes)) (GPU limit \(MemoryUnits.label(budget.gpuWorkingSetLimit)), RAM \(MemoryUnits.label(budget.physicalMemory)), reserve \(MemoryUnits.label(budget.reserve)))")
        line("free + purgeable", MemoryUnits.label(s.strictSpare))
        line("kernel available", "\(MemoryUnits.label(s.kernelAvailable)) (\(s.availablePercent)%)")
        line("file cache", MemoryUnits.label(s.fileCacheBytes))
        line("pressure", "\(s.pressure)")
        line("swap used", MemoryUnits.label(s.swapUsed))

        section("Models")
        for root in [AppPaths.modelsDir] + config.modelSources.map(\.url) {
            for model in ModelDiscovery.scan(root: root) {
                print("  \(model.id)")
                if let spec = try? ModelMemorySpec.read(modelDirectory: model.path) {
                    switch MemoryMath.contextCap(spec, budget: budget.bytes) {
                    case .fits(let tokens, let reservation):
                        line("  fits", "\(tokens) tokens, reserves \(MemoryUnits.label(reservation))", indent: 4)
                    case .tooBig(let needed, _):
                        line("  too big", "needs \(MemoryUnits.label(needed))", indent: 4)
                    }
                }
            }
        }
        print("")
    }

    // MARK: Copy Diagnostics

    @MainActor
    static func report(_ services: AppServices) async -> String {
        var out: [String] = []
        let info = Bundle.main.infoDictionary
        out.append("mlx-bar \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))")
        out.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        out.append("Front door: \(services.frontDoorProblem ?? "serving at \(services.config.baseURL)")")

        out.append("\nEngines")
        for e in services.engineSnapshot?.engines ?? [] {
            out.append("  \(e.displayName): \(e.installedVersion ?? "not installed"), \(e.status)")
        }

        let s = services.servingSnapshot
        out.append("\nMemory: \(MemoryUnits.label(s.counted)) counted of \(MemoryUnits.label(s.budget)) budget, pressure \(s.pressure)")
        for m in s.resident {
            out.append("  \(m.id) on \(m.engine.rawValue): reserves \(MemoryUnits.label(m.reservation)), measured \(m.measured.map(MemoryUnits.label) ?? "—"), cap \(m.contextCap)")
        }
        if let error = s.lastError { out.append("Last error: \(error)") }
        if let notice = s.lastNotice { out.append("Last notice: \(notice)") }
        let optiqStatus = await services.optiq.status
        if let exit = optiqStatus.lastExit { out.append("optiq last exit: \(exit)") }

        out.append("\nRecent requests")
        out.append(contentsOf: tail(AppPaths.logsDir.appendingPathComponent("requests.log"), 20))

        out.append("\nRecent optiq lines")
        let optiqLines = await services.optiq.lastLines(40).filter {
            $0.contains("INFO") || $0.contains("WARN") || $0.contains("ERROR") || $0.contains("Error") || $0.contains("[optiq")
        }
        out.append(contentsOf: optiqLines.suffix(20).map { "  " + String($0.prefix(200)) })

        return scrub(out.joined(separator: "\n"))
    }

    /// Keys never leave mlx-bar (R2).
    static func scrub(_ text: String) -> String {
        text.replacingOccurrences(of: #"sk-mlxbar-[0-9a-f]+"#, with: "sk-mlxbar-…", options: .regularExpression)
    }

    private static func tail(_ url: URL, _ n: Int) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ["  (none)"] }
        return text.split(separator: "\n").suffix(n).map { "  " + $0 }
    }

    // MARK: Formatting

    private static func section(_ title: String) {
        print("\n\(title)")
        print(String(repeating: "─", count: max(title.count, 20)))
    }

    private static func line(_ label: String, _ value: String, indent: Int = 2) {
        let pad = String(repeating: " ", count: indent)
        let key = label.padding(toLength: max(22 - indent, label.count + 1), withPad: " ", startingAt: 0)
        print("\(pad)\(key)\(value)")
    }
}
