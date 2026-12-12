// SPDX-License-Identifier: Apache-2.0
//
// M2's "done when" checks on this Mac (plan §4), against the real model
// folders. Read only: the registry's own files go to a temporary data folder,
// nothing is connected in config, and the Trash is replaced by one that fails
// the test if anything tries to use it.
//
// Runs only when MLXBAR_REGISTRY_PROBE=1, since it asserts what this
// particular Mac holds:
//
//   MLXBAR_REGISTRY_PROBE=1 Scripts/test.sh --filter RegistryRealFolderTests

import Foundation
@testable import MLXBarCore
import XCTest

final class RegistryRealFolderTests: XCTestCase {
    private var data: URL!

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MLXBAR_REGISTRY_PROBE"] == "1",
                          "set MLXBAR_REGISTRY_PROBE=1 to check this Mac's real model folders")
        data = TestTemp.dir.appendingPathComponent("registry-probe-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: data.appendingPathComponent("models"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let data { try? FileManager.default.removeItem(at: data) }
    }

    private func configuration() -> RegistryConfiguration {
        RegistryConfiguration(
            dataDir: data,
            modelsDir: data.appendingPathComponent("models"),
            watchForChanges: false,
            trasher: { url in
                XCTFail("the probe must never move anything: \(url.path)")
                throw CocoaError(.featureUnsupported)
            },
            freeSpace: { _ in nil }
        )
    }

    func testWithNoSourcesThereIsAClearEmptyState() async throws {
        let registry = ModelRegistry(configuration: configuration())
        await registry.start()
        let snap = await registry.snapshot
        print("probe: no sources → emptyState=\(String(describing: snap.emptyState)), sources=\(snap.sources.map(\.kind))")
        XCTAssertEqual(snap.emptyState, .noSourcesConnected)
        XCTAssertTrue(snap.models.isEmpty)
    }

    func testFirstLaunchOffersOnlyLMStudio() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        for c in SourceLocator.candidates(home: home, environment: env) {
            let exists = RegistryFiles.isDirectory(c.path)
            let entries = exists ? RegistryFiles.entries(c.path) : []
            let count = SourceScanner.modelCount(at: c.path, kind: c.kind, options: .init(now: Date(), incompleteWindow: RegistryTuning.incompleteWindow))
            print("probe: candidate \(c.kind.rawValue) \(AppPaths.abbreviateTilde(c.path)) exists=\(exists) entries=\(entries) models=\(count)")
        }
        let suggestions = await ModelRegistry(configuration: configuration()).suggestedSources()
        print("probe: offered \(suggestions.map { "\($0.kind.rawValue) \($0.displayPath) (\($0.modelCount))" })")
        XCTAssertEqual(suggestions.map(\.kind), [.lmStudio])
        XCTAssertEqual(suggestions.first?.path, SourceLocator.lmStudioPath(home: home))
    }

    func testAcceptingLMStudioShowsTheOptiQModelOnceAndFlagsTheEmptyFolders() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lm = SourceLocator.lmStudioPath(home: home)
        let registry = ModelRegistry(configuration: configuration(), connectedSources: [ModelSource(path: lm, kind: .lmStudio)])
        let started = Date()
        await registry.start()
        let snap = await registry.snapshot
        print("probe: scanned LM Studio in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        for m in snap.models {
            print("probe: \(m.clientID) — \(m.health.label)\(m.health.isReady ? "" : ": \(m.health.explanation)"); \(m.category.rawValue) (\(m.classification.confidence.rawValue): \(m.classification.reason)); vision=\(m.classification.vision); engine=\(m.binding.defaultEngine?.rawValue ?? "none") \(m.binding.note ?? ""); size=\(m.sizeLabel); locations=\(m.locations.count); code=\(m.code?.summary ?? "none"); canLoad=\(m.canLoad)")
        }

        let qwen = snap.models.filter { $0.clientID == "mlx-community/Qwen3.5-9B-OptiQ-4bit" }
        XCTAssertEqual(qwen.count, 1, "shown once")
        let m = try XCTUnwrap(qwen.first)
        XCTAssertEqual(m.health, .ready)
        XCTAssertEqual(m.category, .chat)
        XCTAssertTrue(m.classification.vision, "chat with vision")
        XCTAssertEqual(m.binding.defaultEngine, .optiq)
        XCTAssertTrue(m.canLoad, "\(m.loadBlockers)")
        XCTAssertEqual(snap.listable.map(\.clientID), ["mlx-community/Qwen3.5-9B-OptiQ-4bit"])

        let empties = snap.emptyFolders
        print("probe: empty folders: \(empties.map(\.displayPath))")
        XCTAssertEqual(empties.count, 7)
        XCTAssertTrue(snap.offersRemoveAllEmptyFolders)
        XCTAssertNil(snap.emptyState)
    }
}
