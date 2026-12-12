// SPDX-License-Identifier: Apache-2.0
//
// The front door through AnythingLLM's own OpenAI library (plan §12, O4):
// openai-node 4.95.1 from Tests/contract, run by Node against a front door
// with a fake optiq behind it. It lists models, streams a chat, and checks
// that an error after the first chunk surfaces as a thrown error.
//
// Needs `npm ci` in Tests/contract once (node_modules is gitignored). Without
// it, or without Node, the test skips and says how to run it. Starts
// processes, so it runs as its own class in Scripts/test.sh.

import Foundation
import XCTest
@testable import MLXBarCore

final class ContractTests: XCTestCase {
    static var contractDir: URL { EngineTestSupport.packageRoot.appendingPathComponent("Tests/contract", isDirectory: true) }

    static func node() -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let dirs = path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"]
        return dirs.map { URL(fileURLWithPath: $0).appendingPathComponent("node") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func testOpenAINodeSeesTheFrontDoorAsAnythingLLMDoes() async throws {
        let openai = Self.contractDir.appendingPathComponent("node_modules/openai/package.json")
        guard FileManager.default.fileExists(atPath: openai.path) else {
            throw XCTSkip("run `npm ci` in Tests/contract to install openai-node 4.95.1")
        }
        guard let node = Self.node() else { throw XCTSkip("Node isn't installed") }
        let pkg = try JSONSerialization.jsonObject(with: Data(contentsOf: openai)) as? [String: Any]
        XCTAssertEqual(pkg?["version"] as? String, "4.95.1", "not the version AnythingLLM pins")

        let world = try FakeOptiqWorld()
        let good = try world.model(), bad = try world.model("errmid")
        let c = world.core(models: [good, bad])
        let door = try await RunningDoor.start(c.core, logsDir: world.logs)

        let p = Process()
        p.executableURL = node
        p.arguments = [Self.contractDir.appendingPathComponent("contract.mjs").path,
                       "http://127.0.0.1:\(door.port)/v1", good.id, bad.id]
        p.currentDirectoryURL = Self.contractDir
        p.environment = ["PATH": node.deletingLastPathComponent().path + ":/usr/bin:/bin",
                         "HOME": ProcessInfo.processInfo.environment["HOME"] ?? "/tmp",
                         "NO_COLOR": "1"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        // A hang fails here rather than holding the run.
        let killer = Task { try await Task.sleep(for: .seconds(90)); p.terminate() }
        let data = try await Task.detached { try out.fileHandleForReading.readToEnd() ?? Data() }.value
        p.waitUntilExit()
        killer.cancel()
        let text = String(decoding: data, as: UTF8.self)

        await door.stop()
        await c.core.stopEverything()

        XCTAssertEqual(p.terminationStatus, 0, text)
        let line = try XCTUnwrap(text.split(separator: "\n").last { $0.hasPrefix("{") })
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(result["failures"] as? [String], [], text)
        let checks = try XCTUnwrap(result["checks"] as? [String: Bool])
        XCTAssertGreaterThanOrEqual(checks.count, 10)
        XCTAssertNotNil(result["inStreamError"] as? [String: Any], "openai-node didn't raise the in-stream error")
    }
}
