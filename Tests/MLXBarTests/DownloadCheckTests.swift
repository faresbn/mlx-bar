// SPDX-License-Identifier: Apache-2.0
//
// The downloader's check, before anything is written (plan §6): file names
// (R4), case collisions (R22), code (R3), disk space (R18), the memory fit,
// and the Hub's reasons for refusing. No process starts here.

import XCTest
@testable import MLXBarCore

final class DownloadCheckTests: XCTestCase {
    let repo = "fake-pub/tiny-model"

    func testCheckListsFilesWithChecksums() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo)
        let check = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
        XCTAssertEqual(check.revision, commit)
        XCTAssertEqual(check.folderName, "fake-pub--tiny-model")
        XCTAssertEqual(Set(check.files.map(\.path)), ["README.md", "config.json", "model.safetensors", "tokenizer_config.json"])
        let weights = try XCTUnwrap(check.files.first { $0.path == "model.safetensors" })
        XCTAssertNotNil(weights.sha256)
        XCTAssertNil(weights.gitOID)
        XCTAssertTrue(check.files.filter { $0.path != "model.safetensors" }.allSatisfy { $0.gitOID != nil && $0.sha256 == nil })
        XCTAssertEqual(check.totalBytes, check.files.reduce(0) { $0 + $1.size })
        XCTAssertTrue(check.warnings.isEmpty)
        XCTAssertTrue(check.fitsBudget)
        XCTAssertEqual(check.bytesOnDisk, 0)
        XCTAssertEqual(check.neededDiskBytes, Int64((Double(check.totalBytes) * 1.1).rounded(.up)))
        XCTAssertTrue(FakeDownloadWorld.listing(w.models).isEmpty, "the check writes nothing")
    }

    /// A branch resolves to its commit, which is what gets pinned.
    func testBranchResolvesToCommit() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo)
        let check = try await w.downloader().check(DownloadRequest(repo: repo, revision: "main"))
        XCTAssertEqual(check.revision, commit)
    }

    /// R4: a listed `../evil` is refused, and nothing is written anywhere.
    func testDotDotNameRefusedAndNothingWritten() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        w.hub.modify(repo) { $0.extraEntries = [("../evil", 10)] }
        let before = FakeDownloadWorld.listing(w.root)
        let d = w.downloader()
        do {
            _ = try await d.check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should refuse")
        } catch {
            XCTAssertEqual(error, .unsafeFileName("../evil"))
        }
        XCTAssertEqual(FakeDownloadWorld.listing(w.root), before, "nothing written")
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.models.deletingLastPathComponent().appendingPathComponent("evil").path))
        XCTAssertFalse(w.hub.requests.contains { $0.contains("/resolve/") }, "no file fetched by a refused listing")
    }

    /// R4 (consultation 7): a listed file without a checksum, small or
    /// large, is refused rather than checked by size alone.
    func testAFileWithoutAChecksumIsRefused() async throws {
        for name in ["config.json", "model.safetensors"] {
            let w = try FakeDownloadWorld()
            let commit = try w.addRepo(repo)
            w.hub.modify(repo) { $0.withoutChecksum = [name] }
            do {
                _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
                XCTFail("\(name) without a checksum was accepted")
            } catch {
                XCTAssertEqual(error, .badListing("\(name) has no valid checksum"))
            }
        }
    }

    func testUnsafeNames() throws {
        for bad in ["../evil", "/etc/passwd", "a/../../b", "a//b", "./x", "~/x", "a\\b", "x\u{0}y", "mlx-bar.json", "MLX-BAR.json",
                    ".cache/huggingface/download/x", ".Cache/x", "", String(repeating: "a", count: 256)] {
            XCTAssertFalse(DownloadSafety.isSafeFileName(bad), bad)
        }
        for good in ["config.json", "optiq/metadata.json", ".gitattributes", "1_Pooling/config.json", "model-00001-of-00002.safetensors"] {
            XCTAssertTrue(DownloadSafety.isSafeFileName(good), good)
        }
        XCTAssertThrowsError(try DownloadSafety.checkNames(["Config.json", "config.json"]))
        XCTAssertThrowsError(try DownloadSafety.checkNames(["optiq", "optiq/x.json"]))
        XCTAssertNoThrow(try DownloadSafety.checkNames(["optiq/a.json", "optiq/b.json", "c.json"]))
        XCTAssertTrue(DownloadSafety.isRepo("mlx-community/Qwen3.5-9B-4bit"))
        for bad in ["mlx-community", "a/b/c", "../x", "a/..", "a--b/c", "a/.b", " a/b", "a/b c"] {
            XCTAssertFalse(DownloadSafety.isRepo(bad), bad)
        }
        XCTAssertFalse(DownloadSafety.isRevision("refs/pr/1"))
        XCTAssertFalse(DownloadSafety.isRevision("../x"))
    }

    func testDuplicateNamesIgnoringCaseRefused() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo)
        w.hub.modify(repo) { $0.extraEntries = [("Config.json", 5)] }
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should refuse")
        } catch {
            guard case .unsafeFileName = error else { return XCTFail("\(error)") }
        }
    }

    /// R22: a folder whose name differs only in case is refused; one with the
    /// exact name is already downloaded.
    func testCaseCollisionRefused() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo)
        try FileManager.default.createDirectory(at: w.models.appendingPathComponent("Fake-Pub--Tiny-Model"), withIntermediateDirectories: true)
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should refuse")
        } catch {
            XCTAssertEqual(error, .nameCollision(existing: "Fake-Pub--Tiny-Model"))
        }
        try FileManager.default.removeItem(at: w.models.appendingPathComponent("Fake-Pub--Tiny-Model"))
        try FileManager.default.createDirectory(at: w.models.appendingPathComponent("fake-pub--tiny-model.PARTIAL"), withIntermediateDirectories: true)
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should refuse")
        } catch {
            XCTAssertEqual(error, .nameCollision(existing: "fake-pub--tiny-model.PARTIAL"))
        }
        try FileManager.default.removeItem(at: w.models.appendingPathComponent("fake-pub--tiny-model.PARTIAL"))
        try FileManager.default.createDirectory(at: w.final(repo), withIntermediateDirectories: true)
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should refuse")
        } catch {
            guard case .alreadyDownloaded = error else { return XCTFail("\(error)") }
        }
    }

    /// R18: not enough free disk for the size plus 10%: refused, nothing
    /// written.
    func testNotEnoughSpaceRefused() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo)
        let d = w.downloader(free: 1_000)
        do {
            _ = try await d.check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("should refuse")
        } catch {
            guard case .notEnoughSpace(let needed, let available) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(available, 1_000)
            XCTAssertGreaterThan(needed, 2 * 1024 * 1024)
        }
        XCTAssertTrue(FakeDownloadWorld.listing(w.models).isEmpty)
        // Exactly enough passes.
        let ok = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
        let exact = w.downloader(free: ok.neededDiskBytes)
        _ = try await exact.check(DownloadRequest(repo: repo, revision: commit))
    }

    /// R3: code in the repo is a warning the UI shows; starting needs it
    /// accepted.
    func testCodeIsAWarningToAccept() async throws {
        let w = try FakeDownloadWorld()
        let commit = try w.addRepo(repo, extra: [
            "modeling_evil.py": Data("import os\n".utf8),
            "processor_config.json": Data(#"{"auto_map": {"AutoProcessor": "x.Y"}}"#.utf8),
        ])
        let d = w.downloader()
        let check = try await d.check(DownloadRequest(repo: repo, revision: commit))
        XCTAssertEqual(check.warnings, [.containsCode(pythonFiles: ["modeling_evil.py"], autoMapIn: ["processor_config.json"])])
        XCTAssertTrue(check.warnings[0].description.contains("won't load it until you allow it"))
        do {
            try await d.start(check)
            XCTFail("should need confirmation")
        } catch {
            XCTAssertEqual(error, .needsConfirmation(check.warnings))
        }
        XCTAssertTrue(FakeDownloadWorld.listing(w.models).isEmpty, "nothing written before it's accepted")
    }

    /// The fit uses the Hub's config and the weight sizes. A 20.7 GB model on
    /// this Mac's budget is too big, as a warning.
    func testMemoryFit() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo)
        let small = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
        guard case .fits(let tokens, _) = small.memory else { return XCTFail("\(String(describing: small.memory))") }
        XCTAssertEqual(tokens, MemoryMath.contextCeiling)
        XCTAssertEqual(small.memorySpec?.weightBytes, 2 * 1024 * 1024)

        w.hub.modify(repo) { $0.extraEntries = [("model-00002-of-00002.safetensors", 20_000_000_000)] }
        let big = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
        XCTAssertFalse(big.fitsBudget)
        guard case .tooBigForThisMac = big.warnings.first else { return XCTFail("\(big.warnings)") }
    }

    /// The Hub's reasons: gated, missing revision, unknown repo, no network.
    func testHubReasons() async throws {
        let w = try FakeDownloadWorld(installHF: false)
        let commit = try w.addRepo(repo, gated: "manual")
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("gated")
        } catch {
            guard case .gated(let r, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(r, repo)
            XCTAssertTrue(error.description.contains("https://huggingface.co/\(repo)"))
        }
        // With a token, a file the Hub still refuses says why.
        w.hub.resolveStatus = (403, ["X-Error-Code": "GatedRepo", "X-Error-Message": "Access to model \(repo) is restricted."])
        do {
            _ = try await w.downloader(token: "hf_test_token").check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("gated with token")
        } catch {
            XCTAssertEqual(error, .gated(repo: repo, reason: "Access to model \(repo) is restricted."))
        }
        w.hub.resolveStatus = nil
        w.hub.modify(repo) { $0.gated = nil }

        let wrong = String(repeating: "0", count: 40)
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: wrong))
            XCTFail("missing revision")
        } catch {
            XCTAssertEqual(error, .revisionNotFound(repo: repo, revision: wrong, reason: "Invalid rev id: \(wrong)"))
        }
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: "fake-pub/nope", revision: commit))
            XCTFail("unknown repo")
        } catch {
            XCTAssertEqual(error, .repoNotFound(repo: "fake-pub/nope", reason: "Invalid username or password."))
        }
        w.hub.networkDown = true
        do {
            _ = try await w.downloader().check(DownloadRequest(repo: repo, revision: commit))
            XCTFail("no network")
        } catch {
            guard case .network = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(FakeDownloadWorld.listing(w.models).isEmpty)
    }

    func testHubErrorMappingAndLinks() {
        XCTAssertEqual(HubClient.error(status: 429, code: nil, message: "slow down", repo: "a/b", revision: "r"), .rateLimited(reason: "slow down"))
        XCTAssertEqual(HubClient.error(status: 500, code: nil, message: nil, repo: "a/b", revision: "r"), .hub(status: 500, reason: nil))
        XCTAssertEqual(HubClient.nextLink(#"<https://huggingface.co/api/models/a/b/tree/x?cursor=abc>; rel="next""#)?.absoluteString,
                       "https://huggingface.co/api/models/a/b/tree/x?cursor=abc")
        XCTAssertNil(HubClient.nextLink(#"<https://x>; rel="prev""#))
        XCTAssertEqual(Downloader.reason(from: ["downloading", "\u{1B}[1m\u{1B}[31mError: Access denied.\u{1B}[0m", "Hint: set HF_DEBUG=1"]),
                       "Error: Access denied.")
    }

    /// The git blob id matches git's own hashing (`git hash-object`).
    func testGitBlobID() throws {
        let w = try FakeDownloadWorld(installHF: false)
        let file = w.root.appendingPathComponent("hello.txt")
        try Data("hello\n".utf8).write(to: file)
        XCTAssertEqual(DownloadFiles.hash(file.path, gitSize: 6, progress: { _ in }), "ce013625030ba8dba906f756967f9e9ca394464a")
    }

    /// hf's environment is mlx-bar's own: nothing inherited but HOME and the
    /// language, Xet's chunk cache off, no token unless given, and the token
    /// only in the environment.
    func testHFEnvironment() throws {
        let w = try FakeDownloadWorld(installHF: false)
        let env = Downloader.hfEnvironment(w.options())
        XCTAssertEqual(env["HF_HOME"], w.work.appendingPathComponent("hf-home").path)
        XCTAssertEqual(env["HF_HUB_DISABLE_TELEMETRY"], "1")
        XCTAssertEqual(env["HF_HUB_DISABLE_PROGRESS_BARS"], "1")
        XCTAssertEqual(env["HF_HUB_DISABLE_UPDATE_CHECK"], "1")
        XCTAssertEqual(env["HF_XET_CHUNK_CACHE_SIZE_BYTES"], "0")
        XCTAssertEqual(env["HF_HUB_DISABLE_IMPLICIT_TOKEN"], "1")
        XCTAssertNil(env["HF_TOKEN"], "an inherited token never passes")
        XCTAssertTrue(env["TMPDIR"]!.hasPrefix(w.work.path))
        XCTAssertEqual(Set(env.keys), ["HOME", "LANG", "NO_COLOR", "PATH", "TMPDIR", "PYTHONNOUSERSITE", "HF_HOME",
                                       "HF_HUB_DISABLE_TELEMETRY", "HF_HUB_DISABLE_PROGRESS_BARS", "HF_HUB_DISABLE_UPDATE_CHECK",
                                       "HF_XET_CHUNK_CACHE_SIZE_BYTES", "HF_HUB_DISABLE_IMPLICIT_TOKEN"])
        let withToken = Downloader.hfEnvironment(w.options(token: "hf_given"))
        XCTAssertEqual(withToken["HF_TOKEN"], "hf_given")
        XCTAssertNil(withToken["HF_HUB_DISABLE_IMPLICIT_TOKEN"])
    }

    /// The receipt keeps reading receipts written before `gitOID` existed.
    func testReceiptStaysCompatible() throws {
        let old = #"{"status":"complete","repo":"a/b","files":[{"path":"config.json","size":3,"sha256":null}]}"#
        let r = try JSONDecoder().decode(ModelReceipt.self, from: Data(old.utf8))
        XCTAssertNil(r.files?.first?.gitOID)
        let new = ModelReceipt(status: ModelReceipt.downloading, repo: "a/b", revision: String(repeating: "a", count: 40),
                               files: [.init(path: "x", size: 1, sha256: nil, gitOID: String(repeating: "b", count: 40))])
        let back = try JSONDecoder().decode(ModelReceipt.self, from: try JSONEncoder().encode(new))
        XCTAssertEqual(back, new)
    }
}
