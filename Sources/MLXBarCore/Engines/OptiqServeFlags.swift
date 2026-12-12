// SPDX-License-Identifier: Apache-2.0
//
// Every flag mlx-bar passes to `optiq serve`, in one place (plan §11, R30).
//
// Launch code builds optiq's command line from these constants, and the
// install check (EngineVerifier) confirms each one is in the installed
// optiq's help. So a future optiq that drops or renames a flag fails at
// install, with the flag named, rather than at a model start.
//
// optiq forwards what it doesn't know to `mlx_lm.server` (optiq 0.8.2
// `cli.py`, `serve` docstring: "All extra arguments are forwarded to
// mlx_lm.server (--model, --host, --port, …)"), so those three are checked
// against mlx_lm.server's help instead.
//
// Checked against optiq 0.8.2's `cli.py` (serve's click options, lines
// 2711–2884) on 2026-11-15.

public enum OptiqServeFlags {
    // optiq's own
    public static let mtp = "--mtp"
    public static let mtpDepth = "--mtp-depth"
    public static let kvConfig = "--kv-config"
    /// Takes `auto`, `on` or `off` since optiq 0.8.0.
    public static let streamExperts = "--stream-experts"
    public static let idleTimeout = "--idle-timeout"
    public static let maxContext = "--max-context"
    public static let maxConcurrent = "--max-concurrent"
    public static let contextScale = "--context-scale"
    /// The off form of `--allow-model-switch`.
    public static let singleModel = "--single-model"
    /// With `exit`: leave with status 3 when generation dies (Metal OOM).
    public static let onGenerationDeath = "--on-generation-death"

    // mlx_lm.server's, forwarded by optiq
    public static let model = "--model"
    public static let host = "--host"
    public static let port = "--port"

    public enum StreamExperts: String, Sendable, CaseIterable { case auto, on, off }
    public static let generationDeathExit = "exit"

    /// Must appear in `optiq serve --help`.
    public static let optiqOwn: [String] = [
        mtp, mtpDepth, kvConfig, streamExperts, idleTimeout, maxContext,
        maxConcurrent, contextScale, singleModel, onGenerationDeath,
    ]
    /// Must appear in `mlx_lm.server --help`.
    public static let forwardedToMLXLM: [String] = [model, host, port]

    public static var all: [String] { optiqOwn + forwardedToMLXLM }

    /// The flags missing from a help text. A flag counts as present only as a
    /// whole word, so `--mtp` isn't satisfied by `--mtp-depth`.
    public static func missing(_ flags: [String], in help: String) -> [String] {
        flags.filter { flag in
            var searchStart = help.startIndex
            while let r = help.range(of: flag, range: searchStart..<help.endIndex) {
                let after = r.upperBound < help.endIndex ? help[r.upperBound] : " "
                let before = r.lowerBound > help.startIndex ? help[help.index(before: r.lowerBound)] : " "
                let boundaryAfter = !(after.isLetter || after.isNumber || after == "-" || after == "_")
                let boundaryBefore = !(before.isLetter || before.isNumber || before == "-")
                if boundaryAfter && boundaryBefore { return false }
                searchStart = r.upperBound
            }
            return true
        }
    }
}
