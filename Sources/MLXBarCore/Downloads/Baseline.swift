// SPDX-License-Identifier: Apache-2.0
//
// The baseline: the one model mlx-bar recommends downloading on first
// launch, picked by the Mac's memory (Fares, 2026-11-15; plan §1).
//
// Each row is pinned to the exact commit checked when M4 was built, with its
// download size and the date of the check. The table changes only at an
// mlx-bar release (research §14.2). If Qwen4's open weights ship before the
// first release, the 32 GB row is re-picked (plan §1).
//
// Checked 2026-11-15, at each row's pinned revision, from the Hub API
// (`/api/models/<repo>/revision/<rev>` and `/tree/<rev>?recursive=true`, and
// every `.json` file at that revision except the LFS-stored tokenizer.json):
//   • not gated (`gated: false`), not private, not disabled
//   • no `.py` file anywhere in the repo
//   • no `auto_map` key in any config (plan §11, R3)
//   • the 9B plain row carries its vision weights: 333 `vision_tower.*`
//     tensors in its weight index, and a `vision_config` in config.json
// The download size is the sum of the tree's file sizes, in bytes.
//
// Which row a Mac gets: Apple sells memory in binary gigabytes, so a "16 GB"
// Mac reports 17,179,869,184 bytes in `hw.memsize` (17.18 decimal GB). The
// rows are read as the size on Apple's spec sheet: bytes / 2^30, rounded to
// the nearest whole number, compared with 16, 24 and 32. For every memory
// size Apple has shipped (8, 16, 18, 24, 32, 36, 48 GB and up) this gives the
// same row as comparing decimal bytes with 16e9, 24e9 and 32e9; rounding
// keeps it right if a Mac ever reports a little less than its spec-sheet
// figure, where a decimal reading of a hypothetical 23.5 GiB would round up
// a row and a floor would round down.

import Darwin
import Foundation

public struct BaselineRow: Sendable, Equatable, Identifiable {
    public enum Tier: String, Sendable, CaseIterable {
        case under16, from16to24, from24to32, from32
    }

    public var tier: Tier
    /// Spec-sheet GB, inclusive.
    public var minGB: Int
    /// Spec-sheet GB, exclusive. nil for the top row.
    public var maxGB: Int?
    public var repo: String
    /// The commit, pinned.
    public var revision: String
    /// Sum of the repo's files at `revision`, in bytes.
    public var downloadBytes: Int64
    public var fileCount: Int
    /// The engine that runs it best (research §6).
    public var engine: EngineID
    /// "Qwen3.5-9B", for the first-launch window.
    public var displayName: String
    /// Why this row, in a line.
    public var why: String
    /// When the row's revision and checks were confirmed (ISO date).
    public var checkedOn: String

    public var id: String { repo }

    public var request: DownloadRequest {
        DownloadRequest(repo: repo, revision: revision, expectedBytes: downloadBytes)
    }

    /// "Qwen3.5-4B (4.0 GB), recommended for 16 GB".
    public func recommendation(forMemoryBytes bytes: UInt64) -> String {
        "\(displayName) (\(MemoryUnits.label(downloadBytes))), recommended for \(Baseline.specSheetGB(bytes)) GB"
    }
}

public enum Baseline {
    public static let rows: [BaselineRow] = [
        BaselineRow(
            tier: .under16, minGB: 0, maxGB: 16,
            repo: "mlx-community/Qwen3.5-4B-OptiQ-4bit",
            revision: "4d4b423e71999777417dd587f429c9ad06e15dc0",
            downloadBytes: 4_043_620_982, fileCount: 16, engine: .optiq,
            displayName: "Qwen3.5-4B",
            why: "The best build at about 4 GB, with vision.",
            checkedOn: "2026-11-15"
        ),
        BaselineRow(
            // Fares, 2026-11-16: the everyday model on a 16 GB Mac is the 4B,
            // with 64K of context beside EmbeddingGemma; a 9B (the OptiQ one)
            // is for harder work, loaded when asked for. Tested on the M5.
            tier: .from16to24, minGB: 16, maxGB: 24,
            repo: "mlx-community/Qwen3.5-4B-OptiQ-4bit",
            revision: "4d4b423e71999777417dd587f429c9ad06e15dc0",
            downloadBytes: 4_043_620_982, fileCount: 16, engine: .optiq,
            displayName: "Qwen3.5-4B",
            why: "Room for 64K of context and the embedding model beside it, with vision.",
            checkedOn: "2026-11-15"
        ),
        BaselineRow(
            tier: .from24to32, minGB: 24, maxGB: 32,
            repo: "mlx-community/gemma-4-12B-it-qat-OptiQ-4bit",
            revision: "5fbb5d97b1219b5e12735cc0e865bae1dd8e8fce",
            downloadBytes: 9_036_403_471, fileCount: 14, engine: .optiq,
            displayName: "Gemma 4 12B",
            why: "The QAT OptiQ build, the one with a published score.",
            checkedOn: "2026-11-15"
        ),
        BaselineRow(
            tier: .from32, minGB: 32, maxGB: nil,
            repo: "mlx-community/Qwen3.8-27B-OptiQ-4bit",
            revision: "a95c2908fa8ca27cbf29ed86da9a658d14093b63",
            downloadBytes: 20_681_937_182, fileCount: 20, engine: .optiq,
            displayName: "Qwen3.8-27B",
            why: "The strongest dense Qwen that fits.",
            checkedOn: "2026-11-15"
        ),
    ]

    /// The Mac's memory in bytes, from `hw.memsize`.
    public static func memoryBytes() -> UInt64 {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.memsize", &value, &size, nil, 0) == 0, value > 0 { return value }
        return ProcessInfo.processInfo.physicalMemory
    }

    /// The figure on Apple's spec sheet: bytes / 2^30, rounded.
    public static func specSheetGB(_ bytes: UInt64) -> Int {
        Int((Double(bytes) / 1_073_741_824).rounded())
    }

    public static func pick(memoryBytes bytes: UInt64) -> BaselineRow {
        let gb = specSheetGB(bytes)
        return rows.first { gb >= $0.minGB && ($0.maxGB.map { gb < $0 } ?? true) } ?? rows[0]
    }

    /// This Mac's row.
    public static func forThisMac() -> BaselineRow {
        pick(memoryBytes: memoryBytes())
    }
}
