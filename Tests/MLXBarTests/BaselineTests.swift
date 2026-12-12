// SPDX-License-Identifier: Apache-2.0
//
// The baseline table (plan §1, §6): each Mac's memory gets the right row,
// and the rows are pinned.

import XCTest
@testable import MLXBarCore

final class BaselineTests: XCTestCase {
    static let gib: UInt64 = 1 << 30

    func testEachMacGetsItsRow() {
        let cases: [(UInt64, BaselineRow.Tier, String)] = [
            (8 * Self.gib, .under16, "mlx-community/Qwen3.5-4B-OptiQ-4bit"),
            (17_179_869_184, .from16to24, "mlx-community/Qwen3.5-4B-OptiQ-4bit"),   // a "16 GB" Mac, 17.18 decimal GB
            (18 * Self.gib, .from16to24, "mlx-community/Qwen3.5-4B-OptiQ-4bit"),
            (24 * Self.gib, .from24to32, "mlx-community/gemma-4-12B-it-qat-OptiQ-4bit"),
            (32 * Self.gib, .from32, "mlx-community/Qwen3.8-27B-OptiQ-4bit"),
            (36 * Self.gib, .from32, "mlx-community/Qwen3.8-27B-OptiQ-4bit"),
            (48 * Self.gib, .from32, "mlx-community/Qwen3.8-27B-OptiQ-4bit"),
        ]
        for (bytes, tier, repo) in cases {
            let row = Baseline.pick(memoryBytes: bytes)
            XCTAssertEqual(row.tier, tier, "\(bytes) bytes")
            XCTAssertEqual(row.repo, repo, "\(bytes) bytes")
        }
    }

    /// The spec-sheet reading agrees with the decimal one for every shipped
    /// size, and holds a little either side of each.
    func testSpecSheetReadingMatchesDecimalForShippedSizes() {
        for gb in [8, 16, 18, 24, 32, 36, 48, 64, 96, 128, 192] {
            let bytes = UInt64(gb) * Self.gib
            let decimal = Double(bytes) / 1e9
            let decimalTier: BaselineRow.Tier = decimal < 16 ? .under16 : decimal < 24 ? .from16to24 : decimal < 32 ? .from24to32 : .from32
            XCTAssertEqual(Baseline.pick(memoryBytes: bytes).tier, decimalTier, "\(gb) GB")
            XCTAssertEqual(Baseline.pick(memoryBytes: bytes - 200 * 1024 * 1024).tier, decimalTier, "\(gb) GB, slightly under")
        }
        XCTAssertEqual(Baseline.specSheetGB(17_179_869_184), 16)
    }

    func testRowsArePinned() {
        XCTAssertEqual(Baseline.rows.count, 4)
        for row in Baseline.rows {
            XCTAssertTrue(DownloadSafety.isCommit(row.revision), row.repo)
            XCTAssertTrue(DownloadSafety.isRepo(row.repo), row.repo)
            XCTAssertEqual(row.checkedOn, "2026-11-15")
            XCTAssertGreaterThan(row.downloadBytes, 1_000_000_000)
            XCTAssertEqual(row.request.revision, row.revision)
        }
        // Contiguous, with no gaps or overlaps.
        for (a, b) in zip(Baseline.rows, Baseline.rows.dropFirst()) { XCTAssertEqual(a.maxGB, b.minGB) }
        XCTAssertNil(Baseline.rows.last?.maxGB)
        let sixteen = Baseline.pick(memoryBytes: 17_179_869_184)
        XCTAssertEqual(sixteen.engine, .optiq)
        XCTAssertEqual(sixteen.recommendation(forMemoryBytes: 17_179_869_184), "Qwen3.5-4B (4.0 GB), recommended for 16 GB")
    }

    func testThisMacReadsHwMemsize() {
        XCTAssertEqual(Baseline.memoryBytes(), ProcessInfo.processInfo.physicalMemory)
    }
}
