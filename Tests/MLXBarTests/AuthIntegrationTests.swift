// SPDX-License-Identifier: Apache-2.0
//
// Proves against a real optiq what the per-launch engine key claims: started
// through `OptiqEngine`, with the key in `OPTIQ_API_KEY`, optiq 0.8.2 accepts
// exactly that key and refuses a missing or wrong one (`optiq/auth.py`,
// `check()`), and the key never shows in the process listing (R2).
//
// Cheap by construction: the auth layer wraps every handler, and mlx-lm 404s
// an unrecognised path after auth has run. So POSTing to a path that doesn't
// exist separates "refused" (401) from "let through" (404) without loading
// much beyond the model.
//
// The real engine folder is reached through a link from a throwaway layout,
// so OPTIQ_HOME, logs and run records all land in the test folder, never in
// mlx-bar's real data folder.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class AuthIntegrationTests: XCTestCase {
    func testPrivatePortAcceptsOnlyTheEngineKey() async throws {
        // OptiqEngine picks its own private port; any free one satisfies the
        // live environment's port check.
        let (optiq, model) = try LiveEnvironment.require(port: OptiqEngine.freePort() ?? 0)
        // optiq = engines/optiq/<folder>/bin/optiq
        let realFolder = optiq.deletingLastPathComponent().deletingLastPathComponent()

        let root = try EngineTestSupport.tempDir("live-auth")
        let layout = EngineLayout(enginesDir: root.appendingPathComponent("engines", isDirectory: true))
        try FileManager.default.createDirectory(at: layout.root(.optiq), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: layout.folder(.optiq, realFolder.lastPathComponent),
                                                   withDestinationURL: realFolder)
        try layout.setCurrent(.optiq, folderName: realFolder.lastPathComponent)
        let runDir = root.appendingPathComponent("run", isDirectory: true)
        let supervisor = Supervisor(helperExecutable: EngineTestSupport.helperExecutable, runDir: runDir)
        let key = EngineKey.generate()
        let engine = OptiqEngine(supervisor: supervisor, layout: layout, key: key,
                                 logsDir: root.appendingPathComponent("logs", isDirectory: true))

        do {
            try await engine.start(model: model, override: .empty, contextCap: 4096, sizeBytes: model.weightsBytes)
        } catch {
            let lines = await engine.lastLines(40).joined(separator: "\n")
            return XCTFail("optiq never became healthy: \(error)\n\(lines)")
        }
        let baseURL = await engine.baseURL
        let base = try XCTUnwrap(baseURL)

        // The key is in the environment, never on the command line.
        let child = try XCTUnwrap(SupervisorRecordStore.all(runDir: runDir).first?.child)
        let argv = ServingTestSupport.commandLine(of: child.pid)
        XCTAssertFalse(argv.isEmpty, "couldn't read optiq's command line")
        XCTAssertFalse(argv.contains(key.value), "the engine key showed up in the process listing")
        XCTAssertTrue(EngineTestSupport.pids(matching: key.value).isEmpty)

        let right = await post(base, token: key.value)
        XCTAssertEqual(right, 404, "the engine key was refused")
        let wrong = await post(base, token: "not-the-engine-key")
        XCTAssertEqual(wrong, 401, "a wrong key was let through")
        let missing = await post(base, token: nil)
        XCTAssertEqual(missing, 401, "a request with no key was let through")

        await engine.stop()
        XCTAssertTrue(SupervisorRecordStore.all(runDir: runDir).isEmpty)
    }

    func testEngineKeysDontRepeatAndNeverPrintTheirValue() {
        let a = EngineKey.generate(), b = EngineKey.generate()
        XCTAssertNotEqual(a, b)
        XCTAssertEqual("\(a)", "set")
        XCTAssertFalse(String(describing: a).contains(a.value))
    }

    /// POST to a deliberately unrouted path. 401 = refused, 404 = let through.
    private func post(_ base: URL, token: String?) async -> Int? {
        var req = URLRequest(url: base.appendingPathComponent("v1/__mlxbar_auth_probe"))
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 10
        guard let (_, response) = try? await URLSession.shared.data(for: req) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode
    }
}
