// SPDX-License-Identifier: Apache-2.0
//
// The downloader against a fake `hf` (Tests/fixtures/downloads/fake-hf.py)
// under the real supervising helper. Runs as its own class in
// Scripts/test.sh, under a hard time limit (R29).
//
// mlx-bar is played by a stand-in process the tests can kill (as in
// SupervisorTests), so "mlx-bar crashed mid-download" can be tested without
// crashing the test runner.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class DownloadProcessTests: XCTestCase {
    let repo = "fake-pub/tiny-model"

    override func setUpWithError() throws {
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: EngineTestSupport.helperExecutable.path),
                      "the MLXBar executable must be built beside the tests")
    }

    func waitFor(_ timeout: TimeInterval = 30, _ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }

    func receiptStatus(_ folder: URL) -> String? { DownloadFiles.readReceipt(folder)?.status }

    // MARK: - The whole way through

    /// The receipt's states, hf's bookkeeping removed, the folder renamed
    /// into place, the completion hook called, and hf's environment.
    func testDownloadsVerifiesAndRegisters() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        w.set("env")
        w.set("slow", "0.01")
        w.set("chunk", "65536")
        let log = CompletionLog()
        let d = w.downloader(onComplete: { url, r in log.add(url, r) })
        let check = try await d.check(DownloadRequest(repo: repo, revision: commit))
        try await d.start(check)

        // While it runs: "downloading", in the .partial folder, with progress
        // from the bytes on disk.
        XCTAssertEqual(receiptStatus(w.partial(repo)), ModelReceipt.downloading)
        let receipt = try XCTUnwrap(DownloadFiles.readReceipt(w.partial(repo)))
        XCTAssertEqual(receipt.repo, repo)
        XCTAssertEqual(receipt.revision, commit)
        XCTAssertEqual(receipt.files?.count, 4)
        let stream = await d.updates()
        let updates = Task {
            var sawPartialProgress = false
            for await all in stream {
                if let s = all.first, s.phase == .downloading, s.bytesDone > 0, s.bytesDone < s.bytesTotal { sawPartialProgress = true }
                if let s = all.first, !s.isActive { break }
            }
            return sawPartialProgress
        }
        let done = await d.waitUntilFinished(repo: repo)
        XCTAssertEqual(done?.phase, .complete, "\(String(describing: done?.error))")
        XCTAssertEqual(done?.folder.lastPathComponent, "fake-pub--tiny-model")
        let progressSeen = await updates.value
        XCTAssertTrue(progressSeen, "progress between 0 and the total was reported")

        // In place, complete, hf's bookkeeping gone.
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.partial(repo).path))
        XCTAssertEqual(receiptStatus(w.final(repo)), ModelReceipt.complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.final(repo).appendingPathComponent(".cache").path))
        XCTAssertEqual(Set(FakeDownloadWorld.listing(w.final(repo))),
                       ["README.md", "config.json", "model.safetensors", "tokenizer_config.json", "mlx-bar.json"])
        XCTAssertEqual(log.calls.count, 1)
        XCTAssertEqual(log.calls.first?.0.lastPathComponent, "fake-pub--tiny-model")
        XCTAssertEqual(log.calls.first?.1.status, ModelReceipt.complete)

        // The registry reads it as mlx-bar's own, by its receipt's repo.
        let inspection = FolderInspector.inspect(w.final(repo).path, context: ModelInspectionContext(
            clientID: repo, publisher: "fake-pub", name: "tiny-model", now: Date().addingTimeInterval(3600), incompleteWindow: 1))
        XCTAssertEqual(inspection.receiptRepo, repo)

        // hf's environment and command line.
        let recorded = try JSONSerialization.jsonObject(with: Data(contentsOf: w.control.appendingPathComponent("env.json"))) as! [String: Any]
        let env = recorded["env"] as! [String: String]
        let argv = recorded["argv"] as! [String]
        XCTAssertEqual(Array(argv.dropFirst()), ["download", repo, "--revision", commit, "--local-dir", w.partial(repo).path])
        XCTAssertEqual(env["HF_HOME"], w.work.appendingPathComponent("hf-home").path)
        XCTAssertEqual(env["HF_XET_CHUNK_CACHE_SIZE_BYTES"], "0")
        XCTAssertEqual(env["HF_HUB_DISABLE_TELEMETRY"], "1")
        XCTAssertEqual(env["HF_HUB_DISABLE_PROGRESS_BARS"], "1")
        XCTAssertNil(env["HF_TOKEN"])
        XCTAssertNil(w.liveHFPid)

        // A second start of the same model is "already downloaded".
        do {
            _ = try await d.check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("already there")
        } catch {
            guard case .alreadyDownloaded = error else { return XCTFail("\(error)") }
        }
    }

    /// A token goes to hf in its environment, never on its command line.
    func testTokenOnlyInEnvironment() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo, weightBytes: 4096)
        w.set("env")
        let token = "hf_test_" + FakeDownloadWorld.randomHex(24)
        let d = w.downloader(token: token)
        try await d.download(DownloadRequest(repo: repo, revision: commit))
        let recorded = try JSONSerialization.jsonObject(with: Data(contentsOf: w.control.appendingPathComponent("env.json"))) as! [String: Any]
        XCTAssertEqual((recorded["env"] as! [String: String])["HF_TOKEN"], token)
        XCTAssertFalse((recorded["argv"] as! [String]).joined(separator: " ").contains(token))
        let logText = (try? String(contentsOf: w.logs.appendingPathComponent("download-fake-pub-tiny-model.log"), encoding: .utf8)) ?? ""
        XCTAssertFalse(logText.contains(token))
    }

    // MARK: - Checksums

    /// A file that doesn't match its checksum fails the download, is removed,
    /// and leaves the receipt "downloading"; resuming fetches it again.
    func testChecksumFailureThenResume() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        w.set("corrupt", "model.safetensors")
        let d = w.downloader()
        do {
            try await d.download(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should fail verification")
        } catch {
            XCTAssertEqual(error, .verificationFailed(["model.safetensors"]))
        }
        XCTAssertEqual(receiptStatus(w.partial(repo)), ModelReceipt.downloading)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.partial(repo).appendingPathComponent("model.safetensors").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.final(repo).path))

        // The small files are checked too, by their git blob id.
        w.clear("corrupt")
        let readme = w.partial(repo).appendingPathComponent("README.md")
        var bytes = try Data(contentsOf: readme)
        bytes[bytes.count - 2] ^= 0x01
        try bytes.write(to: readme)
        let failed = DownloadFiles.verify(folder: w.partial(repo), files: DownloadFiles.readReceipt(w.partial(repo))!.files!) { _ in }
        XCTAssertEqual(failed, ["README.md", "model.safetensors"])
        DownloadFiles.removeFailed(["README.md"], folder: w.partial(repo))

        let report = await d.launchCleanup()
        XCTAssertEqual(report.pending.map(\.repo), [repo])
        try await d.resume(report.pending[0])
        let done = await d.waitUntilFinished(repo: repo)
        XCTAssertEqual(done?.phase, .complete, "\(String(describing: done?.error))")
        XCTAssertEqual(receiptStatus(w.final(repo)), ModelReceipt.complete)
    }

    /// A link planted in place of a file fails verification (R4: no links).
    func testLinkInPlaceOfAFileFails() throws {
        let w = try FakeDownloadWorld(installHF: false)
        let folder = w.models.appendingPathComponent("x--y.partial")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let outside = w.root.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("config.json"), withDestinationURL: outside)
        let failed = DownloadFiles.verify(folder: folder, files: [.init(path: "config.json", size: 2, sha256: nil, gitOID: FakeDownloadWorld.gitOID(Data("{}".utf8)))]) { _ in }
        XCTAssertEqual(failed, ["config.json"])
    }

    /// A receipt entry with no checksum (from before every listing needed
    /// one) isn't verified by its size: it fails, so it's fetched again (R4,
    /// peer re-check of consultation 7).
    func testAFileWithNoChecksumFailsVerification() throws {
        let w = try FakeDownloadWorld(installHF: false)
        let folder = w.models.appendingPathComponent("x--y.partial")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
        let failed = DownloadFiles.verify(folder: folder, files: [.init(path: "config.json", size: 2, sha256: nil, gitOID: nil)]) { _ in }
        XCTAssertEqual(failed, ["config.json"])
    }

    // MARK: - Quit and crash

    /// mlx-bar killed mid-download: no hf is left running, the receipt stays
    /// "downloading", and the next launch, through the real clean-up path
    /// (the supervisor sweep, then `launchCleanup`), offers it for resuming,
    /// removes only the `.partial` folders with no readable receipt or a
    /// cancelled one, and the resume keeps every finished file. The file cut
    /// off part-way starts again, as with the real hf, and its stale partial
    /// is deleted rather than counted.
    func testCrashThenResumeThroughLaunchCleanup() async throws {
        let w = try FakeDownloadWorld()
        // Two shards: the first finishes before the crash, the second doesn't.
        let shard = 2 * 1024 * 1024
        let commit = try w.addRepo(repo, weightBytes: shard, extra: ["model-2.safetensors": FakeDownloadWorld.randomData(shard)])
        w.set("slow", "0.02")
        w.set("chunk", "32768")

        let standIn = try EngineTestSupport.StandIn()
        let first = w.downloader(parent: standIn.identity)
        let check = try await first.check(DownloadRequest(repo: repo, revision: commit))
        try await first.start(check)
        let total = check.totalBytes

        // Let the first shard finish and part of the second land, then
        // "crash" mlx-bar. (The fake writes files in name order:
        // model-2.safetensors before model.safetensors.)
        let shardDone = w.partial(repo).appendingPathComponent("model-2.safetensors")
        let midway = await waitFor {
            FileManager.default.fileExists(atPath: shardDone.path)
                && !DownloadFiles.partialFiles(w.partial(self.repo)).isEmpty
                && DownloadFiles.partialFiles(w.partial(self.repo)).contains { (DownloadFiles.lstatFile($0.path)?.size ?? 0) > 256 * 1024 }
        }
        XCTAssertTrue(midway)
        let hfPid = try XCTUnwrap(w.liveHFPid, "hf is running")
        standIn.kill()
        let gone = await waitFor(20) { w.liveHFPid == nil }
        XCTAssertTrue(gone, "no hf left running after mlx-bar died")
        XCTAssertNotEqual(Darwin.kill(hfPid, 0), 0)
        let interrupted = await first.waitUntilFinished(repo: repo)
        XCTAssertEqual(interrupted?.phase, .interrupted)
        XCTAssertEqual(receiptStatus(w.partial(repo)), ModelReceipt.downloading)
        let files = DownloadFiles.readReceipt(w.partial(repo))!.files!
        let kept = DownloadFiles.bytesOnDisk(folder: w.partial(repo), files: files, partials: false)
        let withPartial = DownloadFiles.bytesOnDisk(folder: w.partial(repo), files: files)
        XCTAssertGreaterThanOrEqual(kept, Int64(shard), "the finished shard is kept")
        XCTAssertGreaterThan(withPartial, kept, "part of the second shard was written")
        XCTAssertLessThan(withPartial, total)
        let stale = DownloadFiles.partialFiles(w.partial(repo))
        XCTAssertEqual(stale.count, 1)
        let shardInode = try FileManager.default.attributesOfItem(atPath: shardDone.path)[.systemFileNumber] as? Int

        // Leftovers the launch must sort out.
        let noReceipt = w.models.appendingPathComponent("other--junk.partial")
        try FileManager.default.createDirectory(at: noReceipt, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: noReceipt.appendingPathComponent("model.safetensors"))
        let corrupt = w.models.appendingPathComponent("other--corrupt.partial")
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: corrupt.appendingPathComponent("mlx-bar.json"))
        let cancelled = w.models.appendingPathComponent("other--cancelled.partial")
        try FileManager.default.createDirectory(at: cancelled, withIntermediateDirectories: true)
        try DownloadFiles.writeReceipt(ModelReceipt(status: ModelReceipt.cancelled, repo: "other/cancelled", revision: commit, files: []), to: cancelled)
        let yours = w.models.appendingPathComponent("someone--model")
        try FileManager.default.createDirectory(at: yours, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: yours.appendingPathComponent("config.json"))

        // The next launch.
        SupervisorSweep.sweep(runDir: w.runDir, grace: 2)
        w.clear("slow")
        let second = w.downloader()
        let report = await second.launchCleanup()
        XCTAssertEqual(report.pending.map(\.repo), [repo])
        XCTAssertEqual(report.pending.first?.revision, commit)
        XCTAssertEqual(report.pending.first?.bytesOnDisk, kept, "what's resumable, without the stale partial")
        XCTAssertEqual(Set(report.removed), ["other--junk.partial", "other--corrupt.partial", "other--cancelled.partial"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: yours.appendingPathComponent("config.json").path), "a model folder is never touched")

        let stream = await second.updates()
        let watch = Task {
            var firstProgress: Int64?
            for await all in stream {
                if let s = all.first, s.phase == .downloading, firstProgress == nil { firstProgress = s.bytesDone }
                if let s = all.first, !s.isActive { break }
            }
            return firstProgress
        }
        try await second.resume(report.pending[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale[0].path), "the stale partial is deleted before hf runs")
        let done = await second.waitUntilFinished(repo: repo)
        XCTAssertEqual(done?.phase, .complete, "\(String(describing: done?.error))")
        let resumedFrom = await watch.value
        XCTAssertEqual(resumedFrom, kept, "the resume starts from the finished files")
        XCTAssertEqual(receiptStatus(w.final(repo)), ModelReceipt.complete)
        for name in ["model.safetensors", "model-2.safetensors"] {
            XCTAssertEqual(try Data(contentsOf: w.final(repo).appendingPathComponent(name)),
                           try Data(contentsOf: w.hub.repos[repo]!.folder.appendingPathComponent(name)), name)
        }
        let finalInode = try FileManager.default.attributesOfItem(atPath: w.final(repo).appendingPathComponent("model-2.safetensors").path)[.systemFileNumber] as? Int
        XCTAssertEqual(finalInode, shardInode, "the finished shard wasn't downloaded again")
    }

    /// A quit (stopAll) leaves the download resumable and hf stopped.
    func testQuitLeavesItResumable() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        w.set("slow", "0.05")
        w.set("chunk", "32768")
        let d = w.downloader()
        try await d.start(try await d.check(DownloadRequest(repo: repo, revision: commit)))
        let started = await waitFor { w.exists("started") && w.liveHFPid != nil }
        XCTAssertTrue(started)
        await d.stopAll()
        let phase = await d.snapshot(repo: repo)?.phase
        XCTAssertEqual(phase, .interrupted)
        let gone = await waitFor(20) { w.liveHFPid == nil }
        XCTAssertTrue(gone)
        XCTAssertEqual(receiptStatus(w.partial(repo)), ModelReceipt.downloading)
        let pending = await d.launchCleanup().pending.map(\.repo)
        XCTAssertEqual(pending, [repo])
    }

    /// Cancelling stops hf and removes the folder.
    func testCancelRemovesTheFolder() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        w.set("slow", "0.05")
        w.set("chunk", "32768")
        let d = w.downloader()
        try await d.start(try await d.check(DownloadRequest(repo: repo, revision: commit)))
        let started = await waitFor { w.exists("started") }
        XCTAssertTrue(started)
        await d.cancel(repo: repo)
        let phase = await d.snapshot(repo: repo)?.phase
        XCTAssertEqual(phase, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.partial(repo).path))
        let gone = await waitFor(20) { w.liveHFPid == nil }
        XCTAssertTrue(gone)
        let pending = await d.launchCleanup().pending
        XCTAssertTrue(pending.isEmpty)
    }

    // MARK: - hf's own errors

    /// hf failing with a reason (a repo that turned gated after the check, or
    /// the connection dropping) is reported with hf's own line, and the
    /// download stays resumable.
    func testHFFailureCarriesItsReason() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        w.set("fail", "Access denied. This repository requires approval.")
        let d = w.downloader()
        do {
            try await d.download(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should fail")
        } catch {
            guard case .hfFailed(let exit, let detail) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(exit, "exited with status 1")
            XCTAssertEqual(detail, "Error: Access denied. This repository requires approval.")
        }
        XCTAssertEqual(receiptStatus(w.partial(repo)), ModelReceipt.downloading)
        let pending = await d.launchCleanup().pending.map(\.repo)
        XCTAssertEqual(pending, [repo])
    }

    /// Without optiq's environment there's no hf: the start says so, and
    /// writes nothing.
    func testNoDownloaderYet() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo)
        let d = w.downloader()
        let check = try await d.check(DownloadRequest(repo: repo, revision: commit))
        do {
            try await d.start(check)
            XCTFail("no hf")
        } catch {
            guard case .downloaderMissing = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(FakeDownloadWorld.listing(w.models).isEmpty)
    }
}
