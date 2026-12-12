// SPDX-License-Identifier: Apache-2.0
//
// EngineManager with the real uv mlx-bar carries (0.13.0), installing a tiny
// stand-in for optiq from a local wheel, so it proves the real commands, the
// hash lock and the confinement without downloading an engine. Runs as its
// own class in Scripts/test.sh.
//
// R5: a lock entry whose hash doesn't match fails the install, names the
// package, and leaves the current install as it was.
//
// Needs Resources/engines/assets.nosync/uv (Scripts/fetch-engine-assets.sh).
// The private Python is kept in MLXBAR_TEST_CACHE between runs, so only the
// first run downloads it (24 MB).

import CryptoKit
import Foundation
import XCTest
@testable import MLXBarCore

final class EngineRealUVTests: XCTestCase {
    var root: URL!
    var assets: URL!
    var locks: URL!
    var layout: EngineLayout!

    override func setUpWithError() throws {
        let uv = EngineTestSupport.packageRoot.appendingPathComponent("Resources/engines/assets.nosync/uv")
        guard FileManager.default.isExecutableFile(atPath: uv.path) else {
            throw XCTSkip("no carried uv; run Scripts/fetch-engine-assets.sh")
        }
        root = try EngineTestSupport.tempDir("real-uv")
        assets = root.appendingPathComponent("assets", isDirectory: true)
        locks = root.appendingPathComponent("locks", isDirectory: true)
        try FileManager.default.createDirectory(at: assets.appendingPathComponent("fake"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: uv, to: assets.appendingPathComponent("uv"))
        layout = EngineLayout(enginesDir: root.appendingPathComponent("mlx bar data/engines", isDirectory: true))
        try FileManager.default.createDirectory(at: layout.enginesDir, withIntermediateDirectories: true)

        // Keep the private Python between runs.
        let env = ProcessInfo.processInfo.environment
        let cache = URL(fileURLWithPath: env["MLXBAR_TEST_CACHE"] ?? EngineTestSupport.scratch.appendingPathComponent("../test-cache").path)
            .standardizedFileURL.appendingPathComponent("python", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: layout.pythonDir, withDestinationURL: cache)
    }

    /// A wheel that answers mlx-bar's optiq checks.
    func makeWheel() throws -> (URL, String) {
        let src = root.appendingPathComponent("wheel-src", isDirectory: true)
        let flags = OptiqServeFlags.optiqOwn.map { "\"  \($0)\"" }.joined(separator: ", ")
        let files: [String: String] = [
            "optiq/__init__.py": "",
            "optiq/cli.py": """
            import sys
            FLAGS = [\(flags)]
            def main():
                a = sys.argv[1:]
                if a[:1] == ["--version"]:
                    print("mlx-optiq, version 0.8.2")
                elif a[:2] == ["serve", "--help"]:
                    print("Usage: optiq serve [OPTIONS]")
                    print("\\n".join(FLAGS))
                return 0
            """,
            "mlx_lm/__init__.py": "",
            "mlx_lm/server.py": "import sys\nif '--help' in sys.argv:\n    print('usage: mlx_lm.server [--model MODEL] [--host HOST] [--port PORT]')\n",
            "mlx_optiq-0.8.2.dist-info/METADATA": "Metadata-Version: 2.1\nName: mlx-optiq\nVersion: 0.8.2\n",
            "mlx_optiq-0.8.2.dist-info/WHEEL": "Wheel-Version: 1.0\nGenerator: mlx-bar-test\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
            "mlx_optiq-0.8.2.dist-info/entry_points.txt": "[console_scripts]\noptiq = optiq.cli:main\n",
        ]
        var record = ""
        for (path, body) in files.sorted(by: { $0.key < $1.key }) {
            let url = src.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: url, atomically: true, encoding: .utf8)
            let digest = Data(SHA256.hash(data: Data(body.utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            record += "\(path),sha256=\(digest),\(body.utf8.count)\n"
        }
        record += "mlx_optiq-0.8.2.dist-info/RECORD,,\n"
        try record.write(to: src.appendingPathComponent("mlx_optiq-0.8.2.dist-info/RECORD"), atomically: true, encoding: .utf8)

        let wheel = assets.appendingPathComponent("fake/mlx_optiq-0.8.2-py3-none-any.whl")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-r", "-X", wheel.path, "."]
        zip.currentDirectoryURL = src
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        let hash = SHA256.hash(data: try Data(contentsOf: wheel)).map { String(format: "%02x", $0) }.joined()
        return (wheel, hash)
    }

    func writeLock(hash: String) throws {
        let text = """
        # mlx-bar-engine: optiq
        # mlx-bar-version: 0.8.2
        # mlx-bar-python: 3.13.16
        # mlx-bar-executable: optiq
        # mlx-bar-disk-estimate-bytes: 1000000
        # mlx-bar-verify-imports: optiq mlx_lm
        mlx-optiq @ file://{MLXBAR_ENGINE_ASSETS}/fake/mlx_optiq-0.8.2-py3-none-any.whl \\
            --hash=sha256:\(hash)

        """
        try text.write(to: locks.appendingPathComponent("optiq-0.8.2.lock.txt"), atomically: true, encoding: .utf8)
    }

    func manager() -> EngineManager {
        let logs = root.appendingPathComponent("mlx bar data/logs", isDirectory: true)
        let sup = Supervisor(helperExecutable: EngineTestSupport.helperExecutable,
                             runDir: root.appendingPathComponent("mlx bar data/run", isDirectory: true))
        return EngineManager(
            layout: layout, catalog: EngineCatalog(lockDirs: [locks], assetsDir: assets), supervisor: sup,
            options: EngineManagerOptions(logsDir: logs, commandLineTools: CommandLineTools(isInstalled: { _ in false }, requestInstall: { _ in }),
                                          verifyTimeLimit: 60, syncTimeLimit: 300))
    }

    func testRealUVInstallsVerifiesAndLeavesNoCache() async throws {
        let (_, hash) = try makeWheel()
        try writeLock(hash: hash)
        let m = manager()
        try await m.install(.optiq)
        let snap = await m.snapshot().engine(.optiq)
        XCTAssertEqual(snap?.status, .installed, snap?.lastError ?? "")
        XCTAssertEqual(snap?.lastVerification?.passed, true)
        XCTAssertEqual(layout.versionFolders(.optiq), ["0.8.2"])
        XCTAssertNotNil(layout.currentExecutable(.optiq))
        XCTAssertEqual(m.cacheBytes(), 0, "uv's cache is emptied")
        // uv wrote nothing outside its folders: no ~/.cache/uv was needed, and
        // the environment's Python is mlx-bar's private one.
        let cfg = try String(contentsOf: layout.folder(.optiq, "0.8.2").appendingPathComponent("pyvenv.cfg"), encoding: .utf8)
        XCTAssertTrue(cfg.contains("version_info = 3.13.16"), cfg)
    }

    /// R5: a tampered lock entry fails the install and changes nothing.
    func testTamperedHashFailsAndLeavesTheInstall() async throws {
        let (_, hash) = try makeWheel()
        try writeLock(hash: hash)
        try await manager().install(.optiq)
        XCTAssertEqual(layout.versionFolders(.optiq), ["0.8.2"])

        let tampered = String(hash.reversed())
        try writeLock(hash: tampered)
        let m = manager()
        do {
            try await m.repair(.optiq)
            XCTFail("installed a package whose hash doesn't match")
        } catch let EngineInstallError.commandFailed(_, detail, package) {
            XCTAssertEqual(package, "mlx-optiq", detail)
            XCTAssertTrue(detail.lowercased().contains("hash"), detail)
        }
        XCTAssertEqual(layout.versionFolders(.optiq), ["0.8.2"], "the current install is untouched")
        XCTAssertEqual(layout.currentFolderName(.optiq), "0.8.2")
        let v = await m.check(.optiq)
        XCTAssertEqual(v?.passed, true, "the existing install still works")
    }
}
