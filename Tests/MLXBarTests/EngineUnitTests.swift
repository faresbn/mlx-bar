// SPDX-License-Identifier: Apache-2.0
//
// M1's tests that start no process: the lock files, the layout and pointer,
// uv's progress lines, the confined environments, the flag list, backups,
// Terminal links, other copies of the engines.

import Foundation
import XCTest
@testable import MLXBarCore

final class EngineLockTests: XCTestCase {
    var enginesResources: URL { EngineTestSupport.packageRoot.appendingPathComponent("Resources/engines") }

    /// The committed lock files parse, and every package is hash-locked.
    func testCommittedLocksParse() throws {
        let optiq = try EngineLock(contentsOf: enginesResources.appendingPathComponent("optiq-0.8.2.lock.txt"))
        XCTAssertEqual(optiq.engine, .optiq)
        XCTAssertEqual(optiq.version, "0.8.2")
        XCTAssertEqual(optiq.python, "3.13.16")
        XCTAssertEqual(optiq.executable, "optiq")
        XCTAssertEqual(optiq.entry(named: "mlx-optiq")?.version, "0.8.2")
        XCTAssertEqual(optiq.entry(named: "mlx-lm")?.version, "0.32.2")
        XCTAssertTrue(optiq.entries.allSatisfy { !$0.hashes.isEmpty && $0.hashes.allSatisfy { $0.hasPrefix("sha256:") } })
        XCTAssertTrue(optiq.assetPaths.isEmpty, "optiq comes entirely from PyPI")

        let omlx = try EngineLock(contentsOf: enginesResources.appendingPathComponent("omlx-0.7.3.lock.txt"))
        XCTAssertEqual(omlx.engine, .omlx)
        XCTAssertEqual(omlx.version, "0.7.3")
        XCTAssertTrue(omlx.entries.allSatisfy { !$0.hashes.isEmpty })
        // oMLX's wheel and its four git-only dependencies come from the app.
        let carried = Set(omlx.assetPaths.map { String($0.split(separator: "/").last!.split(separator: "-").first!) })
        XCTAssertEqual(carried, ["omlx", "mlx_lm", "mlx_vlm", "mlx_audio", "mlx_embeddings"])
        XCTAssertEqual(omlx.entry(named: "omlx")?.hashes, ["sha256:9b09aa8f5f446ec2feba6c11f3ba16892580f4ac083b0e640867136d7e38a67d"])
        XCTAssertNil(omlx.entries.first { ($0.url ?? "").hasPrefix("git+") }, "no git dependency may reach a user's Mac")
        XCTAssertFalse(omlx.text.contains(FileManager.default.homeDirectoryForCurrentUser.path), "no path of this Mac in a committed lock")
    }

    func testCommittedManifestCoversEveryCarriedFile() throws {
        let manifest = try String(contentsOf: enginesResources.appendingPathComponent("assets.sha256"), encoding: .utf8)
        let listed = Set(manifest.split(separator: "\n").filter { !$0.hasPrefix("#") }.compactMap { $0.split(separator: " ").last.map(String.init) })
        let omlx = try EngineLock(contentsOf: enginesResources.appendingPathComponent("omlx-0.7.3.lock.txt"))
        XCTAssertTrue(listed.contains("uv"))
        for path in omlx.assetPaths { XCTAssertTrue(listed.contains(path), "\(path) isn't checksummed in assets.sha256") }
    }

    func testResolvedTextPointsAtAssetsFolderWithSpacesEncoded() throws {
        let omlx = try EngineLock(contentsOf: enginesResources.appendingPathComponent("omlx-0.7.3.lock.txt"))
        let dir = URL(fileURLWithPath: "/Users/x/Application Support/mlx-bar.app/Contents/Resources/engines")
        let text = omlx.requirementsText(assetsDir: dir)
        XCTAssertFalse(text.contains(EngineLock.assetsToken))
        XCTAssertTrue(text.contains("omlx @ file:///Users/x/Application%20Support/mlx-bar.app/Contents/Resources/engines/omlx-0.7.3/omlx-0.7.3-cp313"))
        XCTAssertFalse(text.contains("# mlx-bar-"), "mlx-bar's header isn't uv's business")
    }

    func testAnUnhashedEntryIsRefused() {
        let text = """
        # mlx-bar-engine: optiq
        # mlx-bar-version: 1
        # mlx-bar-python: 3.13.16
        # mlx-bar-executable: optiq
        # mlx-bar-disk-estimate-bytes: 1
        mlx-optiq==1 \\
            --hash=sha256:aa
        sneaky==2.0
        """
        XCTAssertThrowsError(try EngineLock(text: text)) { XCTAssertEqual($0 as? EngineLock.ParseError, .unhashed("sneaky")) }
    }

    func testMissingHeaderIsRefused() {
        XCTAssertThrowsError(try EngineLock(text: "a==1 --hash=sha256:aa")) {
            XCTAssertEqual($0 as? EngineLock.ParseError, .missingHeader("engine"))
        }
    }

    func testAlternatesAndRequirementLines() throws {
        let w = try FakeEngineWorld()
        try w.addLock(.optiq, "0.8.2", alternate: "fakepkg==0.9 --hash=sha256:bb")
        let lock = try XCTUnwrap(w.catalog.lock(.optiq, version: "0.8.2"))
        XCTAssertEqual(lock.alternates["fakepkg"], "fakepkg==0.9 --hash=sha256:bb")
        XCTAssertEqual(lock.requirementLine(for: "fakepkg", assetsDir: w.assets), "fakepkg==1.0 --hash=sha256:" + String(repeating: "a", count: 64))
    }

    func testVersionOrderAndCatalogPicks() throws {
        XCTAssertEqual(engineVersionCompare("0.8.10", "0.8.2"), .orderedDescending)
        XCTAssertEqual(engineVersionCompare("0.8.2", "0.8.2"), .orderedSame)
        XCTAssertEqual(engineVersionCompare("0.8.2", "0.8.3-test"), .orderedAscending)
        let w = try FakeEngineWorld()
        try w.addLock(.optiq, "0.8.1")
        try w.addLock(.optiq, "0.8.2")
        try w.addLock(.omlx, "0.7.3")
        let c = w.catalog
        XCTAssertEqual(c.current(.optiq)?.version, "0.8.2")
        XCTAssertEqual(c.previous(.optiq, before: "0.8.2")?.version, "0.8.1")
        XCTAssertNil(c.previous(.optiq, before: "0.8.1"), "the first release has nothing to roll back to")
        XCTAssertNil(c.previous(.omlx, before: "0.7.3"))
        XCTAssertEqual(c.missingAssets(for: try XCTUnwrap(c.current(.omlx))), [])
    }

    func testMissingCarriedFilesAreNamed() throws {
        let w = try FakeEngineWorld()
        try w.addLock(.omlx, "0.7.3")
        try FileManager.default.removeItem(at: w.assets.appendingPathComponent("omlx-0.7.3/omlx-0.7.3-fake.whl"))
        XCTAssertEqual(w.catalog.missingAssets(for: try XCTUnwrap(w.catalog.current(.omlx))), ["omlx-0.7.3/omlx-0.7.3-fake.whl"])
    }
}

final class EngineLayoutTests: XCTestCase {
    func testPointerSwapAndFolderNaming() throws {
        let w = try FakeEngineWorld()
        let l = w.layout
        try FileManager.default.createDirectory(at: l.folder(.optiq, "0.8.2"), withIntermediateDirectories: true)
        XCTAssertNil(l.currentFolderName(.optiq))
        try l.setCurrent(.optiq, folderName: "0.8.2")
        XCTAssertEqual(l.currentFolderName(.optiq), "0.8.2")
        // A repair of the same version builds beside it.
        XCTAssertEqual(l.newFolderName(.optiq, version: "0.8.2"), "0.8.2-1")
        XCTAssertEqual(l.newFolderName(.optiq, version: "0.8.3"), "0.8.3")
        try FileManager.default.createDirectory(at: l.folder(.optiq, "0.8.2-1"), withIntermediateDirectories: true)
        try l.setCurrent(.optiq, folderName: "0.8.2-1")
        try FileManager.default.removeItem(at: l.folder(.optiq, "0.8.2"))
        XCTAssertEqual(l.newFolderName(.optiq, version: "0.8.2"), "0.8.2", "and the next repair goes back")
        XCTAssertEqual(l.versionFolders(.optiq), ["0.8.2-1"])
    }

    func testPointerRefusesAPath() throws {
        let w = try FakeEngineWorld()
        try FileManager.default.createDirectory(at: w.layout.root(.optiq), withIntermediateDirectories: true)
        try "../../evil\n".write(to: w.layout.pointerURL(.optiq), atomically: true, encoding: .utf8)
        XCTAssertNil(w.layout.currentFolderName(.optiq))
    }

    func testCorruptMarkerIsSetAsideNotDeleted() throws {
        let w = try FakeEngineWorld()
        try FileManager.default.createDirectory(at: w.layout.root(.omlx), withIntermediateDirectories: true)
        try "{not json".write(to: w.layout.markerURL(.omlx), atomically: true, encoding: .utf8)
        XCTAssertNil(w.layout.marker(.omlx))
        let names = try FileManager.default.contentsOfDirectory(atPath: w.layout.root(.omlx).path)
        XCTAssertTrue(names.contains { $0.hasPrefix("installing.corrupt-") }, "\(names)")
    }

    func testEngineLocatorReadsTheSameLayout() throws {
        let w = try FakeEngineWorld()
        let bin = w.layout.folder(.optiq, "0.8.2").appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try EngineTestSupport.writeScript(bin.appendingPathComponent("optiq"), "#!/bin/sh\n")
        try w.layout.setCurrent(.optiq, folderName: "0.8.2")
        XCTAssertEqual(w.layout.currentExecutable(.optiq)?.lastPathComponent, "optiq")
    }
}

final class EngineProgressTests: XCTestCase {
    func testParsesUVLines() {
        var p = UVProgressParser()
        p.consume("Resolved 70 packages in 4.50s")
        XCTAssertEqual(p.progress.total, 70)
        p.consume("Downloading mlx-metal (64.5MiB)")
        p.consume("Downloading pillow (4.6MiB)")
        XCTAssertEqual(p.progress.step, .downloading)
        XCTAssertEqual(p.progress.bytesAnnounced, Int64(64.5 * 1_048_576) + Int64(4.6 * 1_048_576))
        p.consume(" Downloaded pillow")
        XCTAssertEqual(p.progress.completed, 1)
        XCTAssertEqual(p.progress.bytesDone, Int64(4.6 * 1_048_576))
        XCTAssertEqual(p.progress.step.title, "Downloading…")
        p.consume("Prepared 70 packages in 3m 01s")
        XCTAssertEqual(p.progress.step, .installing)
        p.consume(" + mlx==0.32.4")
        XCTAssertEqual(p.progress.completed, 1)
        p.consume("Installed 70 packages in 1.52s")
        XCTAssertEqual(p.progress.completed, 70)
        XCTAssertEqual(p.progress.fraction, 1)
    }

    func testNamesTheFailingPackage() {
        var p = UVProgressParser()
        p.consume("error: Failed to download `mlx-metal==0.32.4`")
        p.consume("  Caused by: Request failed after 3 retries")
        XCTAssertEqual(p.errorPackage, "mlx-metal")
        var q = UVProgressParser()
        q.consume("error: Failed to install: hash mismatch")
        q.consume("  Caused by: Hash mismatch for `fakepkg @ file:///x/fakepkg-1.0-py3-none-any.whl`")
        XCTAssertEqual(q.errorPackage, "fakepkg")
    }

    func testPythonDownloadLine() {
        var p = UVProgressParser()
        p.consume("Downloading cpython-3.13.16-macos-aarch64-none (download) (24.1MiB)")
        XCTAssertEqual(p.progress.bytesAnnounced, Int64(24.1 * 1_048_576))
    }
}

final class EngineEnvironmentTests: XCTestCase {
    /// Scripts/test.sh points TMPDIR and the data folder into the repo's
    /// scratch folder, so these tests write nothing outside the repo.
    func testTestsRunInsideTheRepo() {
        // Any scratch folder iCloud skips: .build.nosync, or MLXBAR_SCRATCH's.
        XCTAssertTrue(EngineTestSupport.scratch.path.contains(".nosync"), EngineTestSupport.scratch.path)
        XCTAssertTrue(AppPaths.baseDir.path.contains(".nosync"), AppPaths.baseDir.path)
    }

    /// uv reads no user config and writes nowhere outside engines/.
    func testUVIsConfinedToTheEnginesFolder() {
        let layout = EngineLayout(enginesDir: URL(fileURLWithPath: "/data/mlx bar/engines"))
        let inherited = ["HOME": "/Users/x", "PATH": "/opt/homebrew/bin:/usr/bin", "UV_INDEX_URL": "https://evil",
                         "PIP_INDEX_URL": "https://evil", "XDG_CONFIG_HOME": "/Users/x/.config", "OPTIQ_API_KEY": "k"]
        let env = EngineEnvironment.uv(layout: layout, inherited: inherited)
        XCTAssertNil(env["UV_INDEX_URL"])
        XCTAssertNil(env["PIP_INDEX_URL"])
        XCTAssertNil(env["OPTIQ_API_KEY"])
        XCTAssertEqual(env["UV_NO_CONFIG"], "1")
        XCTAssertEqual(env["UV_NO_SYSTEM_CONFIG"], "1")
        XCTAssertEqual(env["UV_MANAGED_PYTHON"], "1")
        XCTAssertFalse(env["PATH"]!.contains("/usr/bin"), "no git, no Homebrew")
        for (k, v) in env where k.hasPrefix("UV_") && v.hasPrefix("/") || k.hasPrefix("XDG_") || k == "TMPDIR" {
            XCTAssertTrue(v.hasPrefix("/data/mlx bar/engines/"), "\(k)=\(v) is outside engines/")
        }
    }

    func testEnginesGetTheirOwnHomesAndNoXDG() {
        let layout = EngineLayout(enginesDir: URL(fileURLWithPath: "/d/engines"))
        let inherited = ["HOME": "/Users/x", "OPTIQ_HOME": "/Users/x/.optiq", "OPTIQ_API_KEY": "leak", "XDG_CACHE_HOME": "/c"]
        let optiq = EngineEnvironment.engine(.optiq, layout: layout, inherited: inherited)
        XCTAssertEqual(optiq["OPTIQ_HOME"], "/d/engines/optiq/home")
        XCTAssertNil(optiq["OPTIQ_API_KEY"], "inherited OPTIQ_* are dropped")
        XCTAssertNil(optiq["XDG_CACHE_HOME"], "XDG would move the Hugging Face cache")
        let omlx = EngineEnvironment.engine(.omlx, layout: layout, inherited: inherited)
        XCTAssertEqual(omlx["OMLX_BASE_PATH"], "/d/engines/omlx/home")
    }
}

final class EngineFlagTests: XCTestCase {
    /// R30: the flags live in one list; a help text missing one is caught.
    func testMissingFlagsAreFoundAsWholeWords() {
        let help = "--mtp-depth INTEGER\n --allow-model-switch / --single-model\n --kv-config FILE"
        XCTAssertEqual(OptiqServeFlags.missing(["--mtp", "--single-model", "--kv-config", "--mtp-depth"], in: help), ["--mtp"])
        XCTAssertTrue(OptiqServeFlags.all.contains(OptiqServeFlags.onGenerationDeath))
        XCTAssertEqual(Set(OptiqServeFlags.all).count, OptiqServeFlags.all.count)
    }
}

final class EngineBackupTests: XCTestCase {
    func testEnginesAndModelsAreExcludedAndTheSwitchClearsModels() throws {
        let base = try EngineTestSupport.tempDir("backup")
        BackupExclusion.applyDefaults(baseDir: base)
        XCTAssertTrue(BackupExclusion.isExcluded(base.appendingPathComponent("engines")))
        XCTAssertTrue(BackupExclusion.isExcluded(base.appendingPathComponent("models")))
        XCTAssertFalse(BackupExclusion.modelsAreBackedUp(baseDir: base))

        BackupExclusion.setModelsBackedUp(true, baseDir: base)
        XCTAssertFalse(BackupExclusion.isExcluded(base.appendingPathComponent("models")))
        XCTAssertTrue(BackupExclusion.modelsAreBackedUp(baseDir: base))

        // The next launch keeps the user's choice; engines stay excluded.
        BackupExclusion.applyDefaults(baseDir: base)
        XCTAssertTrue(BackupExclusion.modelsAreBackedUp(baseDir: base))
        XCTAssertTrue(BackupExclusion.isExcluded(base.appendingPathComponent("engines")))
    }
}

final class EngineTerminalLinkTests: XCTestCase {
    func testLinksNeverOverwriteAndRemoveOnlyTheirOwn() async throws {
        let w = try FakeEngineWorld()
        let bin = w.root.appendingPathComponent("local bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // Something of the user's already holds `omlx`.
        try "#!/bin/sh\necho mine\n".write(to: bin.appendingPathComponent("omlx"), atomically: true, encoding: .utf8)
        let links = TerminalLinks(layout: w.layout, binDir: bin, pathProvider: { "/usr/bin:/bin" })

        let status = try await links.makeAvailable()
        XCTAssertEqual(status.linked, [.optiq])
        XCTAssertEqual(status.conflicts[.omlx], "a file")
        XCTAssertEqual(try String(contentsOf: bin.appendingPathComponent("omlx"), encoding: .utf8), "#!/bin/sh\necho mine\n", "left alone")
        XCTAssertEqual(status.binDirOnPATH, false)
        XCTAssertTrue(status.pathLine.hasPrefix("export PATH=\""))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("optiq").path),
                       w.layout.binDir.appendingPathComponent("optiq").path)

        // The launcher runs whichever version `current` names.
        let envBin = w.layout.folder(.optiq, "0.8.2-1").appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: envBin, withIntermediateDirectories: true)
        try EngineTestSupport.writeScript(envBin.appendingPathComponent("optiq"), "#!/bin/sh\necho \"real optiq $1\"\n")
        try w.layout.setCurrent(.optiq, folderName: "0.8.2-1")
        let out = try run(bin.appendingPathComponent("optiq").path, ["--version"])
        XCTAssertEqual(out, "real optiq --version\n")

        let after = await links.remove()
        XCTAssertEqual(after.linked, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: bin.appendingPathComponent("optiq").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bin.appendingPathComponent("omlx").path), "the user's file stays")
    }

    func testOnPathIsDetected() async throws {
        let w = try FakeEngineWorld()
        let bin = w.root.appendingPathComponent("b", isDirectory: true)
        let links = TerminalLinks(layout: w.layout, binDir: bin, pathProvider: { "/usr/bin:\(bin.path)/" })
        let on = await links.status().binDirOnPATH
        XCTAssertEqual(on, true)
    }

    private func run(_ exe: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

final class EngineCopyTests: XCTestCase {
    final class TrashLog: @unchecked Sendable {
        var moved: [URL] = []
        let lock = NSLock()
        func add(_ u: URL) { lock.lock(); moved.append(u); lock.unlock() }
    }

    /// A fixture home with one copy of each kind, plus ~/.omlx.
    func makeHome() throws -> (URL, URL, URL) {
        let root = try EngineTestSupport.tempDir("copies")
        let home = root.appendingPathComponent("home", isDirectory: true)
        let apps = root.appendingPathComponent("Applications", isDirectory: true)
        let brew = root.appendingPathComponent("homebrew", isDirectory: true)
        let fm = FileManager.default
        func mk(_ u: URL) throws { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
        // A planted venv with optiq in ~/.venvs.
        try mk(home.appendingPathComponent(".venvs/old/lib/python3.13/site-packages/mlx_optiq-0.5.24.dist-info"))
        try "x".write(to: home.appendingPathComponent(".venvs/old/lib/python3.13/site-packages/mlx_optiq-0.5.24.dist-info/RECORD"), atomically: true, encoding: .utf8)
        // A venv without either engine.
        try mk(home.appendingPathComponent(".venvs/other/lib/python3.13/site-packages/requests-2.0.dist-info"))
        // oMLX's Mac app.
        try mk(apps.appendingPathComponent("oMLX.app/Contents/Resources/python"))
        let plist: [String: Any] = ["CFBundleIdentifier": "app.omlx.mac", "CFBundleName": "oMLX"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: apps.appendingPathComponent("oMLX.app/Contents/Info.plist"))
        // Homebrew's oMLX and pip into Homebrew's Python.
        try mk(brew.appendingPathComponent("Cellar/omlx/0.7.0"))
        try mk(brew.appendingPathComponent("lib/python3.13/site-packages/mlx_optiq-0.8.0.dist-info"))
        // pipx and uv tools.
        try mk(home.appendingPathComponent(".local/pipx/venvs/mlx-optiq"))
        try mk(home.appendingPathComponent(".local/share/uv/tools/omlx"))
        // ~/.omlx with its own CLI shim and your models: never a copy.
        try mk(home.appendingPathComponent(".omlx/bin"))
        try "#!/bin/sh".write(to: home.appendingPathComponent(".omlx/bin/omlx"), atomically: true, encoding: .utf8)
        try mk(home.appendingPathComponent(".omlx/models/mlx-community--x"))
        return (home, apps, brew)
    }

    func finder(_ home: URL, _ apps: URL, _ brew: URL, _ log: TrashLog) -> EngineCopyFinder {
        EngineCopyFinder(home: home, applicationDirs: [apps], homebrewPrefixes: [brew],
                         protectedDirs: [home.appendingPathComponent(".omlx")],
                         trash: { log.add($0) })
    }

    func testFindsEachKindAndOffersTheRightRemoval() throws {
        let (home, apps, brew) = try makeHome()
        let copies = finder(home, apps, brew, TrashLog()).find()
        func copy(_ kind: EngineCopy.Kind) -> EngineCopy? { copies.first { $0.kind == kind } }

        XCTAssertEqual(copy(.virtualEnvironment)?.engine, .optiq)
        XCTAssertEqual(copy(.virtualEnvironment)?.path.lastPathComponent, "old")
        XCTAssertEqual(copy(.virtualEnvironment)?.removal, .moveToTrash)
        XCTAssertGreaterThan(copy(.virtualEnvironment)?.sizeBytes ?? 0, 0)
        XCTAssertEqual(copy(.omlxApp)?.removal, .moveToTrash)
        XCTAssertEqual(copy(.homebrew)?.removal, .command("brew uninstall omlx"))
        XCTAssertEqual(copy(.pip)?.removal, .command("\(brew.path)/bin/python3.13 -m pip uninstall mlx-optiq"))
        XCTAssertEqual(copy(.pipx)?.removal, .command("pipx uninstall mlx-optiq"))
        XCTAssertEqual(copy(.uvTool)?.removal, .command("uv tool uninstall omlx"))
        XCTAssertFalse(copies.contains { $0.path.path.contains("/.omlx") }, "~/.omlx is never a copy")
        XCTAssertFalse(copies.contains { $0.path.lastPathComponent == "other" })
        XCTAssertEqual(copies.count, 6)
    }

    func testManagedCopiesAreNeverTrashed() throws {
        let (home, apps, brew) = try makeHome()
        let log = TrashLog()
        let f = finder(home, apps, brew, log)
        let brewCopy = try XCTUnwrap(f.find().first { $0.kind == .homebrew })
        XCTAssertThrowsError(try f.moveToTrash(brewCopy)) { XCTAssertEqual($0 as? EngineCopyError, .notTrashable(brewCopy.path.path)) }
        XCTAssertTrue(log.moved.isEmpty)
    }

    func testAPathSwappedForALinkIsRefused() throws {
        let (home, apps, brew) = try makeHome()
        let log = TrashLog()
        let f = finder(home, apps, brew, log)
        let venv = try XCTUnwrap(f.find().first { $0.kind == .virtualEnvironment })
        // Swapped just before the move: the venv becomes a link to the models.
        try FileManager.default.removeItem(at: venv.path)
        try FileManager.default.createSymbolicLink(at: venv.path, withDestinationURL: home.appendingPathComponent(".omlx/models"))
        XCTAssertThrowsError(try f.moveToTrash(venv)) { XCTAssertEqual($0 as? EngineCopyError, .changed(venv.path.path)) }
        XCTAssertTrue(log.moved.isEmpty)
    }

    func testTrashingTheAppLeavesOMLXModels() throws {
        let (home, apps, brew) = try makeHome()
        // Real moves, but inside the fixture: a stand-in Trash folder.
        let fakeTrash = home.deletingLastPathComponent().appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
        let f = EngineCopyFinder(home: home, applicationDirs: [apps], homebrewPrefixes: [brew],
                                 protectedDirs: [home.appendingPathComponent(".omlx")],
                                 trash: { try FileManager.default.moveItem(at: $0, to: fakeTrash.appendingPathComponent($0.lastPathComponent)) })
        let app = try XCTUnwrap(f.find().first { $0.kind == .omlxApp })
        try f.moveToTrash(app)
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.path.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appendingPathComponent(".omlx/models/mlx-community--x").path))
        XCTAssertThrowsError(try f.moveToTrash(EngineCopy(engine: .omlx, kind: .virtualEnvironment,
                                                          path: home.appendingPathComponent(".omlx"), sizeBytes: 0,
                                                          removal: .moveToTrash, fileID: 0)))
    }
}
