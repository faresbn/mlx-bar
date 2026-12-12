// SPDX-License-Identifier: Apache-2.0
//
// The real install, into the real data folder (plan §3, M1's "done when";
// pre-approved for M1). About 2 GB and several minutes, so it runs only by
// hand:
//
//   MLXBAR_REAL_INSTALL=1 MLXBAR_INSTALL_MODE=parallel|sequential \
//     swift test --skip-build --scratch-path … --filter EngineRealInstallTests/testInstall
//
// Each test prints its numbers as `M1-REAL:` lines. It uses the app's own
// code with the lock files and carried assets from the repo, and the
// supervising helper built beside the tests.

import Foundation
import XCTest
@testable import MLXBarCore

final class EngineRealInstallTests: XCTestCase {
    var data: URL { AppPaths.defaultBaseDir }
    var layout: EngineLayout { EngineLayout(enginesDir: data.appendingPathComponent("engines", isDirectory: true)) }

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["MLXBAR_REAL_INSTALL"] == "1" else {
            throw XCTSkip("set MLXBAR_REAL_INSTALL=1 to install into the real data folder")
        }
    }

    func manager(mode: EngineInstallMode = .sequential, extraUV: [String: String] = [:]) -> EngineManager {
        let res = EngineTestSupport.packageRoot.appendingPathComponent("Resources/engines")
        let catalog = EngineCatalog(lockDirs: [res], assetsDir: res.appendingPathComponent("assets.nosync"))
        let supervisor = Supervisor(helperExecutable: EngineTestSupport.helperExecutable,
                                    runDir: data.appendingPathComponent("run", isDirectory: true))
        return EngineManager(layout: layout, catalog: catalog, supervisor: supervisor,
                             options: EngineManagerOptions(uvExtraEnvironment: extraUV, installMode: mode,
                                                           logsDir: data.appendingPathComponent("logs", isDirectory: true)))
    }

    func say(_ s: String) { print("M1-REAL: \(s)") }

    /// A cold install of both engines, timed, with its progress recorded.
    func testInstall() async throws {
        let mode = EngineInstallMode(rawValue: ProcessInfo.processInfo.environment["MLXBAR_INSTALL_MODE"] ?? "") ?? .parallel
        let m = manager(mode: mode)
        let stream = await m.updates()
        let watcher = Task { () -> [String] in
            var lines: [String] = []
            var last: [EngineID: String] = [:]
            let t0 = Date()
            for await s in stream {
                for e in s.engines {
                    let line = e.progress.map { "\($0.step.rawValue) \($0.completed)/\($0.total.map(String.init) ?? "?") \($0.detail)" } ?? "\(e.status)"
                    let stepKey = e.progress?.step.rawValue ?? "\(e.status)"
                    if last[e.id] != stepKey {
                        last[e.id] = stepKey
                        lines.append(String(format: "%6.1fs %@ %@", Date().timeIntervalSince(t0), e.id.rawValue, line))
                    }
                }
                if s.engines.allSatisfy({ $0.status == .installed }) { break }
            }
            return lines
        }
        let start = Date()
        try await m.installAll()
        let seconds = Date().timeIntervalSince(start)
        let steps = await watcher.value
        say("mode=\(mode.rawValue) seconds=\(Int(seconds))")
        steps.forEach { say("step \($0)") }
        let snap = await m.snapshot()
        for e in snap.engines {
            say("\(e.id.rawValue) status=\(e.status) version=\(e.installedVersion ?? "-") folder=\(e.folderName ?? "-") bytes=\(e.folderBytes ?? 0)")
            for c in e.lastVerification?.checks ?? [] { say("  check \(c.passed ? "ok" : "FAIL") \(c.name): \(c.detail)") }
            say("  misaligned binaries: \(e.lastVerification?.misalignedBinaries.count ?? -1)")
            XCTAssertEqual(e.status, .installed)
        }
        say("cache bytes after: \(m.cacheBytes())")
        XCTAssertEqual(m.cacheBytes(), 0)
    }

    func testCheckBoth() async throws {
        let m = manager()
        for e in EngineID.installable {
            let v = await m.check(e)
            say("\(e.rawValue) check passed=\(v?.passed ?? false): \(v?.summary ?? "no install")")
            XCTAssertEqual(v?.passed, true)
        }
    }

    /// Deleting a file inside optiq's environment, then Repair, fixes it.
    func testDeleteAFileThenRepair() async throws {
        let m = manager()
        let folder = try XCTUnwrap(layout.currentFolder(.optiq))
        let victim = folder.appendingPathComponent("lib/python3.13/site-packages/optiq/cli.py")
        try FileManager.default.removeItem(at: victim)
        let broken = await m.check(.optiq)
        say("after deleting optiq/cli.py: passed=\(broken?.passed ?? false): \(broken?.summary ?? "")")
        XCTAssertEqual(broken?.passed, false)
        let start = Date()
        try await m.repair(.optiq)
        say("repair seconds=\(Int(Date().timeIntervalSince(start))) folder=\(layout.currentFolderName(.optiq) ?? "-") folders=\(layout.versionFolders(.optiq)) cache=\(m.cacheBytes())")
        let fixed = await m.check(.optiq)
        XCTAssertEqual(fixed?.passed, true)
        XCTAssertEqual(layout.versionFolders(.optiq).count, 1)
    }

    /// "Network off": uv is pointed at a closed local port as its proxy.
    func testRepairWithNoNetworkFailsCleanly() async throws {
        let before = layout.currentFolderName(.optiq)
        let dead = "http://127.0.0.1:9"
        let m = manager(extraUV: ["HTTPS_PROXY": dead, "HTTP_PROXY": dead, "ALL_PROXY": dead, "UV_HTTP_TIMEOUT": "10"])
        let start = Date()
        do {
            try await m.repair(.optiq)
            XCTFail("repaired with no network")
        } catch {
            say("repair offline failed after \(Int(Date().timeIntervalSince(start)))s: \(error)")
        }
        XCTAssertEqual(layout.currentFolderName(.optiq), before)
        XCTAssertEqual(layout.versionFolders(.optiq), before.map { [$0] } ?? [])
        XCTAssertEqual(m.cacheBytes(), 0)
        let v = await m.check(.optiq)
        say("existing install after the failed repair: passed=\(v?.passed ?? false)")
        XCTAssertEqual(v?.passed, true)
    }

    func testBackupExclusionOnTheRealFolder() throws {
        BackupExclusion.applyDefaults(baseDir: data)
        say("engines excluded=\(BackupExclusion.isExcluded(data.appendingPathComponent("engines"))) models excluded=\(BackupExclusion.isExcluded(data.appendingPathComponent("models")))")
        XCTAssertTrue(BackupExclusion.isExcluded(data.appendingPathComponent("engines")))
        XCTAssertTrue(BackupExclusion.isExcluded(data.appendingPathComponent("models")))
        BackupExclusion.setModelsBackedUp(true, baseDir: data)
        XCTAssertFalse(BackupExclusion.isExcluded(data.appendingPathComponent("models")))
        BackupExclusion.setModelsBackedUp(false, baseDir: data)
        XCTAssertTrue(BackupExclusion.isExcluded(data.appendingPathComponent("models")))
    }

    /// What detection finds on this Mac. Nothing is moved.
    func testFindOtherCopiesOnThisMac() {
        let copies = EngineCopyFinder(trash: { _ in XCTFail("nothing may be moved") }).find()
        say("other copies found: \(copies.count)")
        for c in copies { say("  \(c.summary) at \(c.path.path), \(c.sizeBytes) bytes, \(c.removal)") }
    }
}
