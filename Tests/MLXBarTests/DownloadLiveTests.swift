// SPDX-License-Identifier: Apache-2.0
//
// The real baseline download on this Mac (plan §6, "On this Mac"): runs only
// when MLXBAR_LIVE_DOWNLOAD=1, and it downloads into the real data folder,
// `~/Library/Application Support/mlx-bar/models/`, which the plan approves
// for this Mac's baseline (the 4.0 GB 4B-OptiQ since 2026-11-16). Not part of Scripts/test.sh's run.
//
//   MLXBAR_LIVE_DOWNLOAD=1 swift test --skip-build --filter DownloadLiveTests
//
// It starts the download with a stand-in for mlx-bar, kills the stand-in
// part-way (as a quit or a crash would), checks no `hf` is left, goes
// through the launch clean-up path, resumes, verifies and completes. It
// never loads the model. Along the way it records the size of hf's home,
// where Xet's chunk cache would be, to show it never holds a copy.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class DownloadLiveTests: XCTestCase {
    func say(_ s: String) {
        let line = "[live-download] \(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    func testRealBaselineDownloadSurvivesACrash() async throws {
        guard ProcessInfo.processInfo.environment["MLXBAR_LIVE_DOWNLOAD"] == "1" else {
            throw XCTSkip("set MLXBAR_LIVE_DOWNLOAD=1 to download the real baseline")
        }
        let base = AppPaths.defaultBaseDir
        let models = base.appendingPathComponent("models", isDirectory: true)
        let runDir = try EngineTestSupport.tempDir("live-run").appendingPathComponent("run", isDirectory: true)
        let layout = EngineLayout(enginesDir: base.appendingPathComponent("engines", isDirectory: true))
        let row = Baseline.forThisMac()
        say("hw.memsize \(Baseline.memoryBytes()) bytes → spec-sheet \(Baseline.specSheetGB(Baseline.memoryBytes())) GB → \(row.repo) @ \(row.revision)")
        XCTAssertEqual(row.repo, "mlx-community/Qwen3.5-4B-OptiQ-4bit")

        func options(parent: ProcessIdentity, onComplete: @escaping @Sendable (URL, ModelReceipt) async -> Void = { _, _ in }) -> DownloaderOptions {
            DownloaderOptions(
                modelsDir: models, workDir: base.appendingPathComponent("downloads", isDirectory: true),
                logsDir: base.appendingPathComponent("logs", isDirectory: true), engines: layout,
                supervisor: Supervisor(helperExecutable: EngineTestSupport.helperExecutable, runDir: runDir, parent: parent),
                pollInterval: .seconds(1), onComplete: onComplete
            )
        }
        let hfHome = base.appendingPathComponent("downloads/hf-home", isDirectory: true)
        func hfHomeBytes() -> Int64 { EngineLayout.allocatedSize(of: hfHome) }
        let partial = models.appendingPathComponent("mlx-community--Qwen3.5-4B-OptiQ-4bit.partial", isDirectory: true)
        let final = models.appendingPathComponent("mlx-community--Qwen3.5-4B-OptiQ-4bit", isDirectory: true)

        // 1. Check: free disk first.
        let standIn = try EngineTestSupport.StandIn()
        let first = Downloader(options: options(parent: standIn.identity))
        let check = try await first.check(row.request)
        say("check: \(check.files.count) files, \(check.totalBytes) bytes, needs \(check.neededDiskBytes) free, \(check.freeDiskBytes ?? -1) free; warnings \(check.warnings); memory \(String(describing: check.memory)); gated \(check.gated)")
        XCTAssertEqual(check.revision, row.revision)
        XCTAssertEqual(check.totalBytes, row.downloadBytes)
        XCTAssertTrue(check.warnings.isEmpty)
        let free = try XCTUnwrap(check.freeDiskBytes)
        guard free >= check.neededDiskBytes else {
            throw XCTSkip("not enough free disk: \(free) < \(check.neededDiskBytes)")
        }

        // 2. Start, and stop it part-way by killing the stand-in for mlx-bar.
        let t0 = Date()
        try await first.start(check)
        var maxHFHome: Int64 = 0
        var lastSay = Date.distantPast
        while true {
            let s = await first.snapshot(repo: row.repo)
            maxHFHome = max(maxHFHome, hfHomeBytes())
            if Date().timeIntervalSince(lastSay) > 10 {
                say("downloading: \(s?.bytesDone ?? 0) / \(s?.bytesTotal ?? 0) bytes, \(Int((s?.bytesPerSecond ?? 0) / 1e6)) MB/s, hf home \(maxHFHome) bytes")
                lastSay = Date()
            }
            if let s, !s.isActive { XCTFail("stopped early: \(s.phase) \(String(describing: s.error))"); return }
            if let s, s.bytesDone >= s.bytesTotal * 45 / 100 { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        let beforeKill = await first.snapshot(repo: row.repo)!
        let hfBefore = EngineTestSupport.pids(matching: "hf download mlx-community/Qwen3.5-4B-OptiQ-4bit")
        say("killing mlx-bar's stand-in at \(beforeKill.bytesDone) bytes after \(Int(Date().timeIntervalSince(t0))) s; hf pids \(hfBefore)")
        XCTAssertFalse(hfBefore.isEmpty)
        standIn.kill()
        let gone = EngineTestSupport.waitGone("hf download mlx-community/Qwen3.5-4B-OptiQ-4bit", timeout: 30)
        XCTAssertTrue(gone, "no hf left running")
        let interrupted = await first.waitUntilFinished(repo: row.repo)
        XCTAssertEqual(interrupted?.phase, .interrupted)
        let receipt = try XCTUnwrap(DownloadFiles.readReceipt(partial))
        XCTAssertEqual(receipt.status, ModelReceipt.downloading)
        let atCrash = DownloadFiles.bytesOnDisk(folder: partial, files: receipt.files!)
        let present = (receipt.files ?? []).filter { DownloadFiles.lstatFile(partial.appendingPathComponent($0.path).path)?.size == $0.size }.map(\.path)
        say("after the crash: \(atCrash) bytes on disk; complete files: \(present); receipt \(receipt.status)")

        // 3. The next launch: sweep, clean up, resume.
        let sweep = SupervisorSweep.sweep(runDir: runDir)
        let log = CompletionLog()
        let second = Downloader(options: options(parent: .current, onComplete: { url, r in log.add(url, r) }))
        let report = await second.launchCleanup()
        say("launch: sweep \(sweep); pending \(report.pending.map { "\($0.repo) \($0.bytesOnDisk)/\($0.bytesTotal)" }); removed \(report.removed)")
        XCTAssertEqual(report.pending.map(\.repo), [row.repo])
        XCTAssertTrue(report.removed.isEmpty)
        let t1 = Date()
        try await second.resume(try XCTUnwrap(report.pending.first))
        let resumedAt = await second.snapshot(repo: row.repo)?.bytesDone ?? 0
        say("resumed: progress starts at \(resumedAt) bytes")
        var verifyStart: Date?
        lastSay = .distantPast
        while true {
            let s = await second.snapshot(repo: row.repo)
            maxHFHome = max(maxHFHome, hfHomeBytes())
            if s?.phase == .verifying, verifyStart == nil { verifyStart = Date(); say("verifying after \(Int(Date().timeIntervalSince(t1))) s of downloading") }
            if Date().timeIntervalSince(lastSay) > 10 {
                say("\(s?.phase.rawValue ?? "?"): \(s?.bytesDone ?? 0) / \(s?.bytesTotal ?? 0), \(Int((s?.bytesPerSecond ?? 0) / 1e6)) MB/s, hf home \(maxHFHome) bytes")
                lastSay = Date()
            }
            if let s, !s.isActive { break }
            try await Task.sleep(for: .milliseconds(500))
        }
        let done = await second.snapshot(repo: row.repo)
        let t2 = Date()
        say("finished: \(done?.phase.rawValue ?? "?") \(String(describing: done?.error)); resume+verify \(Int(t2.timeIntervalSince(t1))) s, verify \(verifyStart.map { Int(t2.timeIntervalSince($0)) } ?? -1) s; first run \(Int(t1.timeIntervalSince(t0))) s")
        XCTAssertEqual(done?.phase, .complete)
        XCTAssertEqual(done?.folder.path, final.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.appendingPathComponent(".cache").path))
        XCTAssertEqual(DownloadFiles.readReceipt(final)?.status, ModelReceipt.complete)
        XCTAssertEqual(log.calls.count, 1)

        // It registers: the registry's reading of the folder, without loading.
        let inspection = FolderInspector.inspect(final.path, context: ModelInspectionContext(
            clientID: row.repo, publisher: "mlx-community", name: "Qwen3.5-4B-OptiQ-4bit", now: Date(), incompleteWindow: 0))
        say("registry reads it as \(inspection.health), \(inspection.sizeBytes) bytes, receipt repo \(inspection.receiptRepo ?? "-"), vision weights \(inspection.inputs.visionWeights), code \(String(describing: inspection.code))")
        XCTAssertEqual(inspection.health, .ready)
        XCTAssertEqual(inspection.receiptRepo, row.repo)
        XCTAssertNil(inspection.code)

        // Xet's chunk cache: nothing like a copy of the download in hf's home.
        let xetListing = FileManager.default.enumerator(atPath: hfHome.path)?.allObjects as? [String] ?? []
        say("hf home: max \(maxHFHome) bytes during the download, \(hfHomeBytes()) now; contents: \(xetListing.sorted())")
        XCTAssertLessThan(maxHFHome, 50_000_000, "no chunk cache holding the download")
        XCTAssertFalse(xetListing.contains { $0.lowercased().contains("chunk") }, "no chunk-cache folder")
    }
}
