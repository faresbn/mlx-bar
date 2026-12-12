// SPDX-License-Identifier: Apache-2.0
//
// EngineManager against a fake uv and fake engines (EngineTestSupport), with
// the real supervising helper. Runs as its own class in Scripts/test.sh.
//
// Covers M1's "done when" items that fixtures can prove: version folders and
// the pointer swap, a reported verification failure, repair, update while
// running then roll back (one folder and an empty cache each time), a failed
// download leaving the install working, an interrupted install finished at
// the next launch (R19, R32), the free-space check (R18), the fallbacks.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class EngineInstallTests: XCTestCase {
    var w: FakeEngineWorld!

    override func setUpWithError() throws {
        w = try FakeEngineWorld()
        try w.addLock(.optiq, "0.8.2")
        try w.addLock(.omlx, "0.7.3")
    }

    func calls() -> [(args: String, env: [String: String])] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: w.control.path)) ?? []).filter { $0.hasSuffix(".args") }
        return names.sorted { Int($0.dropFirst(5).dropLast(5))! < Int($1.dropFirst(5).dropLast(5))! }.map { name in
            let args = w.read(name).trimmingCharacters(in: .newlines)
            let envText = w.read(name.replacingOccurrences(of: ".args", with: ".env"))
            var env: [String: String] = [:]
            for line in envText.split(separator: "\n") {
                if let eq = line.firstIndex(of: "=") { env[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
            }
            return (args, env)
        }
    }

    func assertOneCopy(_ e: EngineID, _ folder: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(w.layout.versionFolders(e), [folder], "exactly one version folder", file: file, line: line)
        XCTAssertEqual(w.layout.currentFolderName(e), folder, file: file, line: line)
        XCTAssertNil(w.layout.marker(e), "no installing marker left", file: file, line: line)
    }

    func assertCacheEmpty(file: StaticString = #filePath, line: UInt = #line) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: w.layout.cacheDir.path)) ?? []
        XCTAssertEqual(names, [], "uv's cache is emptied", file: file, line: line)
    }

    // MARK: - Installing

    func testFreshInstallOfBothEnginesWithProgress() async throws {
        let m = w.manager(mode: .sequential)
        let stream = await m.updates()
        let seen = Task { () -> Set<InstallStep> in
            var steps = Set<InstallStep>()
            for await s in stream {
                for e in s.engines { if let p = e.progress { steps.insert(p.step) } }
                if s.engines.allSatisfy({ $0.status == .installed }) { break }
            }
            return steps
        }
        try await m.installAll()
        let steps = await seen.value
        XCTAssertTrue(steps.isSuperset(of: [.downloading, .installing, .checking]), "\(steps)")

        assertOneCopy(.optiq, "0.8.2")
        assertOneCopy(.omlx, "0.7.3")
        assertCacheEmpty()
        let snap = await m.snapshot()
        XCTAssertEqual(snap.engine(.optiq)?.status, .installed)
        XCTAssertEqual(snap.engine(.optiq)?.installedVersion, "0.8.2")
        XCTAssertEqual(snap.engine(.omlx)?.installedVersion, "0.7.3")
        XCTAssertEqual(snap.engine(.optiq)?.lastVerification?.passed, true)
        XCTAssertNotNil(snap.engine(.optiq)?.folderBytes)
        XCTAssertNil(snap.engine(.optiq)?.rollbackVersion, "first release: Roll back hidden")
        XCTAssertNotNil(w.layout.currentRecord(.optiq))
        XCTAssertTrue(FileManager.default.fileExists(atPath: w.layout.folder(.optiq, "0.8.2").appendingPathComponent(EngineLayout.lockCopyName).path))
        XCTAssertTrue(BackupExclusion.isExcluded(w.layout.enginesDir))

        // Every uv call: confined, hash-locked, ready-made packages only.
        let all = calls()
        XCTAssertEqual(all.filter { $0.args.hasPrefix("python install") }.count, 1, "one shared Python")
        let syncs = all.filter { $0.args.hasPrefix("pip sync") }
        XCTAssertEqual(syncs.count, 2)
        for s in syncs {
            XCTAssertTrue(s.args.contains("--require-hashes") && s.args.contains("--no-build"), s.args)
        }
        for c in all {
            XCTAssertEqual(c.env["UV_NO_CONFIG"], "1")
            XCTAssertEqual(c.env["UV_CACHE_DIR"], w.layout.uvCacheDir.path)
            XCTAssertFalse(c.env["PATH"]!.contains("/usr/bin") || c.env["PATH"]!.contains("homebrew"), "no git on the PATH")
            XCTAssertTrue(c.env["XDG_CONFIG_HOME"]!.hasPrefix(w.layout.enginesDir.path))
        }
        // The resolved oMLX requirements point at the carried wheel.
        let req = try String(contentsOf: w.layout.folder(.omlx, "0.7.3").appendingPathComponent(EngineLayout.lockCopyName), encoding: .utf8)
        XCTAssertTrue(req.contains(EngineLock.assetsToken), "the kept copy is the lock as carried")
    }

    func testParallelInstallSharesOnePython() async throws {
        let m = w.manager(mode: .parallel)
        try await m.installAll()
        assertOneCopy(.optiq, "0.8.2")
        assertOneCopy(.omlx, "0.7.3")
        assertCacheEmpty()
        XCTAssertEqual(calls().filter { $0.args.hasPrefix("python install") }.count, 1)
    }

    /// R30: a flag dropped from optiq's help fails the install, named.
    func testAMissingFlagFailsTheInstallAndIsNamed() async throws {
        w.set("optiq-drop-flags", OptiqServeFlags.onGenerationDeath + "\n")
        let m = w.manager()
        do {
            try await m.install(.optiq)
            XCTFail("installed despite a missing flag")
        } catch let EngineInstallError.verificationFailed(summary, _) {
            XCTAssertTrue(summary.contains("--on-generation-death"), summary)
        }
        XCTAssertEqual(w.layout.versionFolders(.optiq), [], "the failed folder is gone")
        XCTAssertNil(w.layout.marker(.optiq))
        let snap = await m.snapshot()
        XCTAssertEqual(snap.engine(.optiq)?.status, .notInstalled)
        XCTAssertTrue(snap.engine(.optiq)?.lastError?.contains("--on-generation-death") ?? false)
        assertCacheEmpty()
    }

    func testAMissingKernelFailsOMLX() async throws {
        w.set("kernel-missing")
        let m = w.manager()
        do { try await m.install(.omlx); XCTFail("installed without its kernels") }
        catch let EngineInstallError.verificationFailed(summary, _) {
            XCTAssertTrue(summary.contains("lowbit"), summary)
        }
    }

    // MARK: - Repair, update, roll back

    func testRepairFixesADeletedFile() async throws {
        let m = w.manager()
        try await m.install(.optiq)
        try FileManager.default.removeItem(at: w.layout.folder(.optiq, "0.8.2").appendingPathComponent("bin/optiq"))
        let v = await m.check(.optiq)
        XCTAssertEqual(v?.passed, false)
        if case .broken = await m.snapshot().engine(.optiq)?.status {} else { XCTFail("not reported broken") }

        try await m.repair(.optiq)
        assertOneCopy(.optiq, "0.8.2-1")
        do { let got = await m.snapshot().engine(.optiq)?.status; XCTAssertEqual(got, .installed) }
        do { let got = await m.check(.optiq)?.passed; XCTAssertEqual(got, true) }
        assertCacheEmpty()
    }

    /// With the network off, Repair fails cleanly and the install still works.
    func testFailedDownloadLeavesTheInstallWorking() async throws {
        let m = w.manager()
        try await m.install(.optiq)
        w.set("sync-fail")
        do { try await m.repair(.optiq); XCTFail("repair succeeded offline") }
        catch let EngineInstallError.commandFailed(_, detail, package) {
            XCTAssertEqual(package, "mlx-metal")
            XCTAssertTrue(detail.contains("Failed to download"), detail)
        }
        assertOneCopy(.optiq, "0.8.2")
        assertCacheEmpty()
        do { let got = await m.check(.optiq)?.passed; XCTAssertEqual(got, true, "the existing install still works") }
        let snap = await m.snapshot().engine(.optiq)
        XCTAssertEqual(snap?.status, .installed)
        XCTAssertTrue(snap?.lastError?.contains("mlx-metal") ?? false)
    }

    /// 5 (consultation 7). optiq's folder isn't swapped while a download is
    /// using it: Repair is refused, with the reason, and nothing changes.
    func testRepairIsRefusedWhileADownloadUsesOptiq() async throws {
        struct DownloadingRuntime: EngineRuntimeControl {
            func drainAndStop(_ engine: EngineID) async -> Bool { false }
            func resume(_ engine: EngineID, wasRunning: Bool) async {}
            func inUse(_ engine: EngineID) async -> String? { engine == .optiq ? "a model is downloading" : nil }
        }
        try await w.manager().install(.optiq)
        let m = w.manager(runtime: DownloadingRuntime())
        do {
            try await m.repair(.optiq)
            XCTFail("repaired under a running download")
        } catch let error as EngineInstallError {
            XCTAssertEqual(error, .inUse(.optiq, "a model is downloading"))
        }
        assertOneCopy(.optiq, "0.8.2")
        let shown = await m.snapshot().engine(.optiq)?.lastError ?? ""
        XCTAssertTrue(shown.contains("downloading"), shown)
    }

    /// Peer re-check of consultation 7. A swap that can't drain the engine
    /// (still answering) is refused and leaves the install as it was; one
    /// refused after draining (a download started meanwhile) lets requests
    /// reach the engine again.
    func testARefusedSwapLeavesTheInstallAndReleasesTheEngine() async throws {
        actor Calls { var list: [String] = []; func add(_ s: String) { list.append(s) } }
        struct BusyRuntime: EngineRuntimeControl {
            func drainAndStop(_ engine: EngineID) async throws -> Bool {
                throw EngineInstallError.inUse(engine, "it's still answering a request")
            }
            func resume(_ engine: EngineID, wasRunning: Bool) async {}
        }
        struct LateDownloadRuntime: EngineRuntimeControl {
            let calls: Calls
            func drainAndStop(_ engine: EngineID) async throws -> Bool { await calls.add("drain"); return true }
            func resume(_ engine: EngineID, wasRunning: Bool) async { await calls.add("resume") }
            func inUse(_ engine: EngineID) async -> String? {
                await calls.list.contains("drain") ? "a model is downloading" : nil
            }
        }
        try await w.manager().install(.optiq)

        do { try await w.manager(runtime: BusyRuntime()).repair(.optiq); XCTFail("swapped under a running answer") }
        catch let error as EngineInstallError { XCTAssertEqual(error, .inUse(.optiq, "it's still answering a request")) }
        assertOneCopy(.optiq, "0.8.2")

        let calls = Calls()
        do { try await w.manager(runtime: LateDownloadRuntime(calls: calls)).repair(.optiq); XCTFail("swapped under a download") }
        catch let error as EngineInstallError { XCTAssertEqual(error, .inUse(.optiq, "a model is downloading")) }
        assertOneCopy(.optiq, "0.8.2")
        let seen = await calls.list
        XCTAssertEqual(seen, ["drain", "resume"], "the engine was left held")
    }

    /// A download that starts after the last check, during the swap itself,
    /// keeps the old folder: it's never deleted under a running process.
    func testAFolderInUseAfterTheSwapIsKept() async throws {
        actor Count { var n = 0; func next() -> Int { n += 1; return n } }
        struct SwapTimeDownload: EngineRuntimeControl {
            let count: Count
            func drainAndStop(_ engine: EngineID) async throws -> Bool { true }
            func resume(_ engine: EngineID, wasRunning: Bool) async {}
            // Before the install, before the record, after the drain: free.
            // After the pointer moves: a download has started.
            func inUse(_ engine: EngineID) async -> String? { await count.next() >= 4 ? "a model is downloading" : nil }
        }
        try await w.manager().install(.optiq)
        try await w.manager(runtime: SwapTimeDownload(count: Count())).repair(.optiq)
        XCTAssertEqual(w.layout.currentFolderName(.optiq), "0.8.2-1")
        XCTAssertEqual(w.layout.versionFolders(.optiq).sorted(), ["0.8.2", "0.8.2-1"], "the old folder was deleted under the download")
    }

    /// 14 (consultation 7). Two engines changed at the same time both
    /// finish: neither empties the shared cache while the other still uses it.
    func testTwoEnginesChangedAtOnceBothFinish() async throws {
        let m = w.manager()
        try await m.install(.optiq)
        async let repaired: Void = m.repair(.optiq)
        async let installed: Void = m.install(.omlx)
        _ = try await (repaired, installed)
        do { let got = await m.snapshot().engine(.optiq)?.status; XCTAssertEqual(got, .installed) }
        do { let got = await m.snapshot().engine(.omlx)?.status; XCTAssertEqual(got, .installed) }
        assertCacheEmpty()
    }

    func testUpdateWhileRunningThenRollBack() async throws {
        let sup = w.supervisor()
        let runtime = FakeRuntime(layout: w.layout, supervisor: sup)
        try await w.manager(runtime: runtime).install(.optiq)
        try await runtime.start()

        // The app now carries 0.8.3 as well.
        try w.addLock(.optiq, "0.8.3")
        let m = w.manager(runtime: runtime)
        var snap = await m.snapshot().engine(.optiq)
        XCTAssertEqual(snap?.updateAvailable, true)
        XCTAssertNil(snap?.rollbackVersion, "nothing older than 0.8.2 is carried")

        try await m.update(.optiq)
        assertOneCopy(.optiq, "0.8.3")
        assertCacheEmpty()
        var log = await runtime.calls
        XCTAssertEqual(log, ["resume optiq false", "start 0.8.2", "drain optiq 0.8.2", "stopped", "resume optiq true", "start 0.8.3"])
        XCTAssertTrue(EngineTestSupport.waitFor {
            SupervisorRecordStore.all(runDir: self.w.runDir).compactMap(\.engineVersion) == ["0.8.3"]
        }, "the run record names the version that runs")
        XCTAssertTrue(EngineTestSupport.waitFor { self.w.read("served").contains(" 0.8.3") }, "restarted on the new version")

        snap = await m.snapshot().engine(.optiq)
        XCTAssertEqual(snap?.rollbackVersion, "0.8.2")
        try await m.rollBack(.optiq)
        assertOneCopy(.optiq, "0.8.2")
        assertCacheEmpty()
        log = await runtime.calls
        XCTAssertEqual(Array(log.suffix(4)), ["drain optiq 0.8.3", "stopped", "resume optiq true", "start 0.8.2"])
        XCTAssertTrue(EngineTestSupport.waitFor {
            SupervisorRecordStore.all(runDir: self.w.runDir).compactMap(\.engineVersion) == ["0.8.2"]
        })
        snap = await m.snapshot().engine(.optiq)
        XCTAssertEqual(snap?.installedVersion, "0.8.2")
        XCTAssertNil(snap?.rollbackVersion)
        await runtime.stopAll()
    }

    // MARK: - Interrupted, no space, missing files

    /// R19, R32: mlx-bar killed mid-install leaves no uv process, and the next
    /// launch finishes the install.
    func testKilledMidInstallThenNextLaunchRepairs() async throws {
        let token = EngineTestSupport.uniqueSleep()
        w.set("sync-sleep", token)
        let standIn = try EngineTestSupport.StandIn()
        let first = w.manager(parent: standIn.identity)
        let install = Task { try await first.install(.optiq) }
        XCTAssertTrue(EngineTestSupport.waitFor(30) { self.w.exists("sync-started") })
        XCTAssertFalse(EngineTestSupport.pids(matching: "^sleep \(token)$").isEmpty)
        if case .working(.install) = await first.snapshot().engine(.optiq)?.status {} else { XCTFail("not working") }
        standIn.kill()   // mlx-bar crashes

        do { try await install.value; XCTFail("finished without mlx-bar") }
        catch { XCTAssertEqual(error as? EngineInstallError, .abandoned) }
        XCTAssertTrue(EngineTestSupport.waitGone("^sleep \(token)$", timeout: 5), "uv outlived mlx-bar")
        XCTAssertNotNil(w.layout.marker(.optiq), "the marker stays for the next launch")
        XCTAssertNil(w.layout.currentFolderName(.optiq), "a half-built folder is never pointed at")

        // The next launch.
        w.clear("sync-sleep")
        SupervisorSweep.sweep(runDir: w.runDir, grace: 1)
        let next = w.manager()
        do { let got = await next.snapshot().engine(.optiq)?.status; XCTAssertEqual(got, .interrupted) }
        await next.resumeInterrupted()
        assertOneCopy(.optiq, "0.8.2")
        do { let got = await next.snapshot().engine(.optiq)?.status; XCTAssertEqual(got, .installed) }
    }

    /// R18: the free-space check fails cleanly, before anything is written.
    func testNotEnoughSpaceFailsBeforeWriting() async throws {
        try w.addLock(.optiq, "0.8.2", estimate: 2_000_000_000)
        let m = w.manager(freeSpace: 1_000_000_000)
        do { try await m.install(.optiq); XCTFail("installed with no space") }
        catch let EngineInstallError.notEnoughSpace(needed, available) {
            XCTAssertEqual(available, 1_000_000_000)
            XCTAssertGreaterThanOrEqual(needed, 2_200_000_000, "the size plus 10%")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.layout.root(.optiq).path))
        XCTAssertTrue(calls().isEmpty, "uv never ran")
    }

    func testMissingCarriedFileIsNamed() async throws {
        try FileManager.default.removeItem(at: w.assets.appendingPathComponent("omlx-0.7.3/omlx-0.7.3-fake.whl"))
        do { try await w.manager().install(.omlx); XCTFail() }
        catch { XCTAssertEqual(error as? EngineInstallError, .missingAssets(["omlx-0.7.3/omlx-0.7.3-fake.whl"])) }
    }

    // MARK: - Fallbacks (research §5)

    func testFirstFallbackUsesTheLocksAlternate() async throws {
        try w.addLock(.optiq, "0.8.2", alternate: "fakepkg==0.9 --hash=sha256:" + String(repeating: "b", count: 64))
        w.set("import-fail")
        w.set("fix-on-install")
        try await w.manager().install(.optiq)
        assertOneCopy(.optiq, "0.8.2")
        let installs = w.read("pip-install.log")
        XCTAssertTrue(installs.contains("--require-hashes") && installs.contains("--no-build"), installs)
        XCTAssertFalse(installs.contains("--no-binary"), "the source build wasn't needed")
    }

    func testSourceBuildNeedsCommandLineToolsAndNamesThePackage() async throws {
        w.set("import-fail")
        let m = w.manager(clt: false)
        do { try await m.install(.optiq); XCTFail() }
        catch { XCTAssertEqual(error as? EngineInstallError, .needsCommandLineTools(package: "fakepkg")) }
        do { let got = await m.snapshot().engine(.optiq)?.status; XCTAssertEqual(got, .needsCommandLineTools(package: "fakepkg")) }
        XCTAssertEqual(w.layout.versionFolders(.optiq), [])
    }

    func testSourceBuildWithCommandLineTools() async throws {
        w.set("import-fail")
        w.set("fix-on-install")
        try await w.manager(clt: true).install(.optiq)
        assertOneCopy(.optiq, "0.8.2")
        XCTAssertTrue(w.read("pip-install.log").contains("--no-binary fakepkg"))
    }

    func testStillFailingAfterTheFallbacksStopsAndNamesThePackage() async throws {
        w.set("import-fail")
        do { try await w.manager(clt: true).install(.optiq); XCTFail() }
        catch let EngineInstallError.verificationFailed(_, package) { XCTAssertEqual(package, "fakepkg") }
        XCTAssertEqual(w.layout.versionFolders(.optiq), [])
    }
}

/// "Move all mlx-bar data to the Trash", against a test data folder.
final class EngineDataRemovalTests: XCTestCase {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testStopsEverythingRemovesLinksAndLeavesConnectedSources() async throws {
        let w = try FakeEngineWorld()
        try w.addLock(.optiq, "0.8.2")
        try await w.manager().install(.optiq)

        // A connected model folder outside the data folder, linked from inside.
        let source = w.root.appendingPathComponent("LM Studio models/pub/model", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "{}".write(to: source.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: w.data.appendingPathComponent("models"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: w.data.appendingPathComponent("models/linked"), withDestinationURL: source)

        // Terminal links, and an engine running under the helper.
        let bin = w.root.appendingPathComponent("local bin", isDirectory: true)
        let links = TerminalLinks(layout: w.layout, binDir: bin, pathProvider: { nil })
        try await links.makeAvailable()
        let token = EngineTestSupport.uniqueSleep()
        _ = try w.supervisor().start(SupervisedCommand(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: [token], environment: [:],
            label: "engine optiq", engine: .optiq, engineVersion: "0.8.2"))
        XCTAssertTrue(EngineTestSupport.waitFor { !EngineTestSupport.pids(matching: "^/bin/sleep \(token)$").isEmpty })

        let calls = Calls()
        let fakeTrash = w.root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
        let removal = DataRemoval(
            baseDir: w.data,
            stopEngines: { calls.add("engines") },
            removeLoginItem: { calls.add("login item") },
            terminalLinks: links,
            trash: { url in
                calls.add("trash \(url.lastPathComponent)")
                try FileManager.default.moveItem(at: url, to: fakeTrash.appendingPathComponent(url.lastPathComponent))
            })
        let summary = await removal.summary()
        XCTAssertEqual(summary.path, w.data)
        XCTAssertGreaterThan(summary.bytes, 0)

        let outcome = try await removal.moveAllToTrash()
        XCTAssertEqual(calls.all, ["engines", "login item", "trash mlx bar data"])
        XCTAssertEqual(outcome.stopped, ["engine optiq"])
        XCTAssertTrue(EngineTestSupport.waitGone("^/bin/sleep \(token)$", timeout: 5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: w.data.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("optiq").path), "links removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.appendingPathComponent("config.json").path), "the connected source is untouched")
    }

    /// The one check against the real Trash, run by hand with
    /// MLXBAR_REAL_TRASH=1: a test data folder inside the repo's scratch
    /// folder goes to the Trash.
    func testRealTrashWithATestDataFolder() async throws {
        guard ProcessInfo.processInfo.environment["MLXBAR_REAL_TRASH"] == "1" else {
            throw XCTSkip("set MLXBAR_REAL_TRASH=1 to move a fixture to the real Trash")
        }
        let base = try EngineTestSupport.tempDir("mlx-bar-test-data")
        try "x".write(to: base.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let removal = DataRemoval(baseDir: base, removeLoginItem: {},
                                  terminalLinks: TerminalLinks(binDir: base.appendingPathComponent("bin"), pathProvider: { nil }))
        try await removal.moveAllToTrash()
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))
    }
}

