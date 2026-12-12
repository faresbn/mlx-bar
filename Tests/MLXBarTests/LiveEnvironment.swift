// SPDX-License-Identifier: Apache-2.0
//
// Live tests start a real optiq. They run only when `MLXBAR_LIVE_MODEL`
// points at a model folder; otherwise they skip, saying how to run them.
//
// Once that variable is set, they're honest: a missing engine, a busy port or
// an engine that never comes up fails the test instead of skipping it.
//
// optiq comes from mlx-bar's real data folder (or `MLXBAR_LIVE_DATA_DIR`),
// since `Scripts/test.sh` points `MLXBAR_DATA_DIR` at a throwaway folder.

import Foundation
import MLXBarCore
import XCTest
@testable import MLXBar

struct LiveTestFailure: Error, CustomStringConvertible {
    let description: String
}

enum LiveEnvironment {
    static let modelKey = "MLXBAR_LIVE_MODEL"
    static let dataDirKey = "MLXBAR_LIVE_DATA_DIR"

    static func require(port: Int) throws -> (optiq: URL, model: DiscoveredModel) {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env[modelKey], !raw.isEmpty else {
            throw XCTSkip("live test: set \(modelKey) to a model folder to run it")
        }
        let dir = URL(fileURLWithPath: AppPaths.expandTilde(raw), isDirectory: true)
        guard let model = ModelDiscovery.inspect(dir, publisher: dir.deletingLastPathComponent().lastPathComponent) else {
            throw LiveTestFailure(description: "\(modelKey) isn't a model folder: \(dir.path)")
        }

        let dataDir = env[dataDirKey].map { URL(fileURLWithPath: AppPaths.expandTilde($0)) }
            ?? AppPaths.defaultBaseDir
        guard let optiq = EngineLocator.optiqExecutable(enginesDir: dataDir.appendingPathComponent("engines")) else {
            throw LiveTestFailure(description: "optiq isn't installed in \(dataDir.path)/engines")
        }

        if PortConflictResolver(host: AppConfig.host, port: port).isPortInUseSync() {
            throw LiveTestFailure(description: "test port \(port) is busy")
        }
        return (optiq, model)
    }
}
