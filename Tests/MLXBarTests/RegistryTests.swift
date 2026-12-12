// SPDX-License-Identifier: Apache-2.0
//
// The registry (plan §4, M2), on fixtures: layouts, flags, sources,
// duplicates, categories, bindings, persistence, watching, Trash and copy.
// Every fixture lives in a temporary folder inside the repo; nothing reads or
// writes a real model source.

import Foundation
@testable import MLXBarCore
import XCTest

final class RegistryLayoutTests: XCTestCase {
    private var fx: RegistryFixture!

    override func setUpWithError() throws { fx = try RegistryFixture("layout") }
    override func tearDown() { fx.cleanUp() }

    private func folderSource(_ url: URL, _ kind: ModelSource.Kind = .folder) -> ModelSource {
        ModelSource(path: url.path, kind: kind)
    }

    func testPlainPublisherModelLayout() async throws {
        let lm = fx.home.appendingPathComponent(".lmstudio/models")
        try fx.model(lm.appendingPathComponent("mlx-community/Qwen3.5-9B-OptiQ-4bit"))
        let registry = await fx.registry([folderSource(lm, .lmStudio)])
        let m = try await registry.snapshot.only("mlx-community/Qwen3.5-9B-OptiQ-4bit")
        XCTAssertEqual(m.health, .ready)
        XCTAssertEqual(m.primaryLocation.layout, .publisherModel)
        XCTAssertEqual(m.primaryLocation.sourceKind, .lmStudio)
        XCTAssertEqual(m.publisher, "mlx-community")
        XCTAssertNotNil(m.facts)
    }

    func testMLXBarOwnPublisherDashDashLayout() async throws {
        try fx.model(fx.modelsDir.appendingPathComponent("mlx-community--Qwen3.5-4B-OptiQ-4bit"))
        let registry = await fx.registry()
        let m = try await registry.snapshot.only("mlx-community/Qwen3.5-4B-OptiQ-4bit")
        XCTAssertEqual(m.primaryLocation.layout, .mlxBar)
        XCTAssertEqual(m.primaryLocation.sourceKind, .mlxBar)
        XCTAssertEqual(m.facts?.id, "mlx-community/Qwen3.5-4B-OptiQ-4bit")
    }

    func testFlatLayoutAsOMLXKeepsThem() async throws {
        let omlx = fx.home.appendingPathComponent(".omlx/models")
        try fx.model(omlx.appendingPathComponent("llama-3b"))
        let registry = await fx.registry([folderSource(omlx, .omlx)])
        let m = try await registry.snapshot.only("llama-3b")
        XCTAssertEqual(m.primaryLocation.layout, .flat)
        XCTAssertNil(m.publisher)
    }

    /// The link-size bug: a cache stores links, whose own size is a few
    /// bytes. The registry follows each link to the real file.
    func testHuggingFaceCacheFollowsLinksToRealFiles() async throws {
        let cache = fx.home.appendingPathComponent(".cache/huggingface/hub")
        let weights = try fx.safetensorsData(["model.layers.0.weight": 4096])
        let entry = try fx.cacheEntry(cache, repo: "mlx-community/Qwen3-0.6B-4bit", files: [
            "config.json": try fx.configData(), "model.safetensors": weights,
        ])
        let registry = await fx.registry([folderSource(cache, .huggingFaceCache)])
        let m = try await registry.snapshot.only("mlx-community/Qwen3-0.6B-4bit")
        XCTAssertEqual(m.health, .ready)
        XCTAssertEqual(m.primaryLocation.layout, .huggingFaceCache)
        XCTAssertEqual(m.primaryLocation.path, entry.path)
        XCTAssertTrue(m.primaryLocation.modelRoot.hasSuffix("/snapshots/0123456789abcdef0123456789abcdef01234567"))
        XCTAssertEqual(m.sizeBytes, Int64(weights.count) + Int64(try fx.configData().count),
                       "sizes must be the real files', not the links'")
        XCTAssertEqual(m.facts?.weightsBytes, Int64(weights.count))
    }

    /// Blobs can themselves be links into a cache-wide shared store.
    func testHuggingFaceCacheTwoHopLinks() async throws {
        let cache = fx.home.appendingPathComponent("hfcache")
        let weights = try fx.safetensorsData(["w": 2048])
        let entry = try fx.cacheEntry(cache, repo: "org/two-hop", files: [
            "config.json": try fx.configData(), "model.safetensors": weights,
        ])
        // Move blob1 (the weights) into the shared store and link to it.
        let shared = cache.appendingPathComponent("blobs/ab/xethash")
        try fx.dir(shared.deletingLastPathComponent())
        let blob = entry.appendingPathComponent("blobs/blob1")
        try FileManager.default.moveItem(at: blob, to: shared)
        try FileManager.default.createSymbolicLink(atPath: blob.path, withDestinationPath: "../../blobs/ab/xethash")
        let registry = await fx.registry([folderSource(cache, .huggingFaceCache)])
        let m = try await registry.snapshot.only("org/two-hop")
        XCTAssertEqual(m.health, .ready)
        XCTAssertEqual(m.facts?.weightsBytes, Int64(weights.count))
    }

    /// LM Studio keeps OptiQ's `optiq/` sidecars at the top of the folder,
    /// while the index still names them `optiq/…` (as the real
    /// Qwen3.5-9B-OptiQ on this Mac does). Either place counts.
    func testOptiQSidecarsAtTopLevelCountAsPresent() async throws {
        let src = fx.root.appendingPathComponent("src")
        let dir = src.appendingPathComponent("mlx-community/Qwen3.5-9B-OptiQ-4bit")
        var config = RegistryFixture.chatConfig
        config["vision_config"] = ["depth": 2, "model_type": "qwen3_5_vision"]
        try fx.json(dir.appendingPathComponent("config.json"), config)
        try fx.safetensors(dir.appendingPathComponent("model-00001-of-00001.safetensors"), ["language_model.w": 64])
        try fx.safetensors(dir.appendingPathComponent("optiq_vision.safetensors"), ["vision_tower.blocks.0.w": 64])
        try fx.write(dir.appendingPathComponent("optiq_metadata.json"), #"{"achieved_bpw":5.2}"#)
        try fx.json(dir.appendingPathComponent("model.safetensors.index.json"), ["weight_map": [
            "language_model.w": "model-00001-of-00001.safetensors",
            "vision_tower.blocks.0.w": "optiq/optiq_vision.safetensors",
        ]])
        fx.age(dir)
        let registry = await fx.registry([folderSource(src)])
        let m = try await registry.snapshot.only("mlx-community/Qwen3.5-9B-OptiQ-4bit")
        XCTAssertEqual(m.health, .ready)
        XCTAssertEqual(m.category, .chat)
        XCTAssertTrue(m.classification.vision)
        XCTAssertEqual(m.binding.defaultEngine, .optiq)
    }
}

// MARK: - Flags

final class RegistryFlagTests: XCTestCase {
    private var fx: RegistryFixture!
    private var src: URL!

    override func setUpWithError() throws {
        fx = try RegistryFixture("flags")
        src = fx.root.appendingPathComponent("src")
        try fx.dir(src)
    }
    override func tearDown() { fx.cleanUp() }

    private func scan() async -> RegistrySnapshot {
        await fx.registry([ModelSource(path: src.path, kind: .folder)]).snapshot
    }

    func testEmptyFolderIsFlaggedEmpty() async throws {
        try fx.dir(src.appendingPathComponent("lmstudio-community/Qwen3-8B-MLX-4bit"))
        let m = try await scan().only("lmstudio-community/Qwen3-8B-MLX-4bit")
        XCTAssertEqual(m.health, .empty)
        XCTAssertTrue(m.health.isFlagged)
        XCTAssertFalse(m.canLoad)
    }

    func testWeightsListedButMissingIsBroken() async throws {
        let dir = src.appendingPathComponent("pub/sharded")
        try fx.json(dir.appendingPathComponent("config.json"), RegistryFixture.chatConfig)
        try fx.safetensors(dir.appendingPathComponent("model-00001-of-00002.safetensors"), ["a": 8])
        try fx.json(dir.appendingPathComponent("model.safetensors.index.json"), ["weight_map": [
            "a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors",
        ]])
        fx.age(dir)
        let m = try await scan().only("pub/sharded")
        guard case .broken(let why) = m.health else { return XCTFail("expected broken, got \(m.health)") }
        XCTAssertTrue(why.contains("model-00002-of-00002.safetensors"), why)
    }

    func testCutOffShardIsBroken() async throws {
        let dir = src.appendingPathComponent("pub/cut")
        try fx.json(dir.appendingPathComponent("config.json"), RegistryFixture.chatConfig)
        try fx.safetensors(dir.appendingPathComponent("model.safetensors"), ["a": 1024], cutOff: 100)
        fx.age(dir)
        let m = try await scan().only("pub/cut")
        guard case .broken(let why) = m.health else { return XCTFail("expected broken, got \(m.health)") }
        XCTAssertTrue(why.contains("cut-off"), why)
    }

    func testDanglingLinkIsBroken() async throws {
        let dir = src.appendingPathComponent("pub/dangling")
        try fx.json(dir.appendingPathComponent("config.json"), RegistryFixture.chatConfig)
        try FileManager.default.createSymbolicLink(
            atPath: dir.appendingPathComponent("model.safetensors").path, withDestinationPath: "/nonexistent/blob"
        )
        fx.age(dir)
        let m = try await scan().only("pub/dangling")
        guard case .broken = m.health else { return XCTFail("expected broken, got \(m.health)") }
    }

    /// The two cache copies trashed on 15 Nov: data in blobs, nothing in the
    /// snapshot naming it.
    func testCacheEntryWithDataButNoNamesIsBroken() async throws {
        let cache = fx.root.appendingPathComponent("hub")
        let entry = cache.appendingPathComponent("models--mlx-community--Qwen3.5-9B-4bit")
        try Data(repeating: 1, count: 5000).write(to: try fx.dir(entry.appendingPathComponent("blobs")).appendingPathComponent("abc"))
        try fx.dir(entry.appendingPathComponent("snapshots/0123"))
        try fx.write(entry.appendingPathComponent("refs/main"), "0123")
        let snap = await fx.registry([ModelSource(path: cache.path, kind: .huggingFaceCache)]).snapshot
        let m = try snap.only("mlx-community/Qwen3.5-9B-4bit")
        guard case .broken(let why) = m.health else { return XCTFail("expected broken, got \(m.health)") }
        XCTAssertTrue(why.contains("no file names"), why)
        XCTAssertEqual(m.sizeBytes, 5000)
        XCTAssertEqual(m.primaryLocation.path, entry.path, "Trash takes the whole cache entry")
    }

    func testNotSureSaysWhatItFound() async throws {
        try fx.json(src.appendingPathComponent("pub/config-only/config.json"), RegistryFixture.chatConfig)
        try fx.safetensors(src.appendingPathComponent("pub/weights-only/model.safetensors"), ["a": 8])
        try fx.write(src.appendingPathComponent("pub/gguf/model-Q4_K_M.gguf"), "GGUF")
        try fx.write(src.appendingPathComponent("pub/readme/README.md"), "hello")
        try fx.json(src.appendingPathComponent("pub/adapter/adapter_config.json"), ["r": 8])
        fx.age(src)
        let snap = await scan()
        let expectations = [
            "pub/config-only": "config.json, but no weights",
            "pub/weights-only": "no config.json",
            "pub/gguf": "GGUF",
            "pub/readme": "README.md",
            "pub/adapter": "LoRA adapter",
        ]
        for (id, phrase) in expectations {
            let m = try snap.only(id)
            guard case .notSure(let why) = m.health else { XCTFail("\(id): expected not sure, got \(m.health)"); continue }
            XCTAssertTrue(why.contains(phrase), "\(id): \(why)")
        }
    }

    /// R24: another app still writing a model. Shards appear over time; it's
    /// incomplete (never loadable) until the last one lands.
    func testModelWhoseShardsAppearOverTimeIsIncompleteThenReady() async throws {
        let dir = src.appendingPathComponent("pub/arriving")
        try fx.json(dir.appendingPathComponent("config.json"), RegistryFixture.chatConfig)
        try fx.safetensors(dir.appendingPathComponent("model-00001-of-00002.safetensors"), ["a": 8])
        try fx.json(dir.appendingPathComponent("model.safetensors.index.json"), ["weight_map": [
            "a": "model-00001-of-00002.safetensors", "b": "model-00002-of-00002.safetensors",
        ]])
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        var m = try await registry.snapshot.only("pub/arriving")
        XCTAssertTrue(m.health.isIncomplete, "\(m.health)")
        XCTAssertFalse(m.canLoad)

        try fx.safetensors(dir.appendingPathComponent("model-00002-of-00002.safetensors"), ["b": 8])
        await registry.rescan()
        m = try await registry.snapshot.only("pub/arriving")
        XCTAssertEqual(m.health, .ready)
        XCTAssertTrue(m.canLoad)
    }

    func testPartialDownloadFilesMeanIncomplete() async throws {
        let dir = try fx.model(src.appendingPathComponent("pub/partial"))
        try fx.write(dir.appendingPathComponent(".cache/huggingface/download/model.safetensors.incomplete"), "x")
        let m = try await scan().only("pub/partial")
        XCTAssertTrue(m.health.isIncomplete, "\(m.health)")
    }

    func testReceiptSayingDownloadingMeansIncomplete() async throws {
        let dir = try fx.model(fx.modelsDir.appendingPathComponent("org--dl"))
        try fx.json(dir.appendingPathComponent("mlx-bar.json"), ["status": "downloading", "repo": "Org/DL"])
        let m = try await fx.registry().snapshot.only("Org/DL")
        XCTAssertTrue(m.health.isIncomplete, "\(m.health)")
    }
}

// MARK: - Sources

final class RegistrySourceTests: XCTestCase {
    private var fx: RegistryFixture!

    override func setUpWithError() throws { fx = try RegistryFixture("sources") }
    override func tearDown() { fx.cleanUp() }

    func testDefaultPathsWithAndWithoutHuggingFaceVariables() {
        let home = URL(fileURLWithPath: "/Users/someone")
        XCTAssertEqual(SourceLocator.lmStudioPath(home: home), "/Users/someone/.lmstudio/models")
        XCTAssertEqual(SourceLocator.omlxDefaultPath(home: home), "/Users/someone/.omlx/models")
        XCTAssertEqual(SourceLocator.huggingFaceCachePath(home: home, environment: [:]),
                       "/Users/someone/.cache/huggingface/hub")
        XCTAssertEqual(SourceLocator.huggingFaceCachePath(home: home, environment: ["HF_HOME": "/Volumes/X/hf"]),
                       "/Volumes/X/hf/hub")
        XCTAssertEqual(SourceLocator.huggingFaceCachePath(home: home, environment: ["HF_HOME": "~/hf"]),
                       "/Users/someone/hf/hub")
        XCTAssertEqual(SourceLocator.huggingFaceCachePath(
            home: home, environment: ["HF_HOME": "/Volumes/X/hf", "HF_HUB_CACHE": "/Volumes/Y/cache"]
        ), "/Volumes/Y/cache", "HF_HUB_CACHE wins over HF_HOME")
        XCTAssertEqual(SourceLocator.huggingFaceCachePath(home: home, environment: ["HF_HOME": ""]),
                       "/Users/someone/.cache/huggingface/hub", "an empty variable is ignored")
    }

    func testOMLXSettingsFoldersAreCandidates() throws {
        try fx.json(fx.home.appendingPathComponent(".omlx/settings.json"), [
            "auth": ["api_key": "secret"],
            "model": ["model_dirs": ["/Volumes/Models/a", "~/b"], "model_dir": "/Volumes/Models/old"],
        ])
        XCTAssertEqual(SourceLocator.omlxSettingsFolders(home: fx.home),
                       ["/Volumes/Models/a", fx.home.appendingPathComponent("b").path, "/Volumes/Models/old"])
        let kinds = SourceLocator.candidates(home: fx.home, environment: [:]).filter { $0.kind == .omlx }.map(\.path)
        XCTAssertEqual(kinds.count, 4)
    }

    /// Offered only where the folder exists and holds a model. This Mac's
    /// case: LM Studio has one; the cache holds only lock files; no ~/.omlx.
    func testOffersOnlyExistingSourcesThatHoldAModel() async throws {
        let lm = fx.home.appendingPathComponent(".lmstudio/models")
        try fx.model(lm.appendingPathComponent("mlx-community/Qwen3.5-9B-OptiQ-4bit"))
        try fx.dir(lm.appendingPathComponent("lmstudio-community/Qwen3-8B-MLX-4bit"))
        let hub = fx.home.appendingPathComponent(".cache/huggingface/hub")
        try fx.dir(hub.appendingPathComponent(".locks/models--x--y"))
        try fx.dir(fx.home.appendingPathComponent(".omlx/models"))   // exists, empty

        let registry = ModelRegistry(configuration: fx.configuration())
        let suggestions = await registry.suggestedSources()
        XCTAssertEqual(suggestions.map(\.kind), [.lmStudio])
        XCTAssertEqual(suggestions.first?.path, lm.path)
        XCTAssertEqual(suggestions.first?.modelCount, 1)
        XCTAssertEqual(suggestions.first?.modelSource.kind, .lmStudio)

        // Connected: no longer offered.
        await registry.setConnectedSources([ModelSource(path: lm.path, kind: .lmStudio)])
        let after = await registry.suggestedSources()
        XCTAssertTrue(after.isEmpty)
    }

    func testExistingButEmptySourceIsNotOffered() async throws {
        try fx.dir(fx.home.appendingPathComponent(".lmstudio/models/pub/empty"))
        let suggestions = await ModelRegistry(configuration: fx.configuration()).suggestedSources()
        XCTAssertTrue(suggestions.isEmpty)
    }

    func testEmptyStates() async throws {
        var registry = await fx.registry()
        var snap = await registry.snapshot
        XCTAssertEqual(snap.emptyState, .noSourcesConnected)
        XCTAssertEqual(snap.sources.map(\.kind), [.mlxBar])
        XCTAssertFalse(snap.offersRemoveAllEmptyFolders)

        let src = fx.root.appendingPathComponent("src")
        try fx.dir(src.appendingPathComponent("pub/empty"))
        registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        snap = await registry.snapshot
        XCTAssertEqual(snap.emptyState, .noUsableModels)
        XCTAssertTrue(snap.offersRemoveAllEmptyFolders)
    }

    /// S4: a source that disappears shows as missing, its models unavailable,
    /// and comes back by itself.
    func testMissingSourceComesBackByItself() async throws {
        let src = fx.root.appendingPathComponent("drive")
        let moved = fx.root.appendingPathComponent("drive-unplugged")
        try fx.model(src.appendingPathComponent("pub/model"))
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        var m = try await registry.snapshot.only("pub/model")
        XCTAssertTrue(m.isAvailable)

        try FileManager.default.moveItem(at: src, to: moved)
        await registry.checkSources()
        var snap = await registry.snapshot
        XCTAssertEqual(snap.sources.last?.status, .missing)
        m = try snap.only("pub/model")
        XCTAssertFalse(m.isAvailable)
        XCTAssertFalse(m.canLoad)
        XCTAssertTrue(snap.listable.isEmpty)

        try FileManager.default.moveItem(at: moved, to: src)
        await registry.checkSources()
        snap = await registry.snapshot
        XCTAssertEqual(snap.sources.last?.status, .available)
        XCTAssertTrue(try snap.only("pub/model").canLoad)
    }

    /// O6: rescans on folder changes (FSEvents), not on every menu open.
    func testFolderChangeTriggersRescan() async throws {
        let src = fx.root.appendingPathComponent("watched")
        try fx.dir(src)
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)], watch: true)
        let updates = await registry.updates()
        try fx.model(src.appendingPathComponent("pub/new-model"))

        let found = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await snap in updates where snap.models.contains(where: { $0.clientID == "pub/new-model" }) {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        await registry.stop()
        XCTAssertTrue(found, "an FSEvents change should rescan the source within 15 s")
    }
}

// MARK: - Duplicates, identity, collisions

final class RegistryIdentityTests: XCTestCase {
    private var fx: RegistryFixture!

    override func setUpWithError() throws { fx = try RegistryFixture("identity") }
    override func tearDown() { fx.cleanUp() }

    func testLinkAliasIsOneModelWithBothLocations() async throws {
        let a = fx.root.appendingPathComponent("a"), b = fx.root.appendingPathComponent("b")
        let real = try fx.model(a.appendingPathComponent("pub/model"))
        try fx.link(b.appendingPathComponent("pub/model"), to: real)
        let snap = await fx.registry([
            ModelSource(path: a.path, kind: .folder), ModelSource(path: b.path, kind: .folder),
        ]).snapshot
        let m = try snap.only("pub/model")
        XCTAssertEqual(m.locations.count, 2)
        XCTAssertEqual(m.locations.map(\.sourceID.path), [a.path, b.path].map { SourceID(path: $0).path })
        XCTAssertEqual(snap.listable.count, 1)
    }

    func testSameFilesOnDiskThroughHardLinksAreOneModel() async throws {
        let a = fx.root.appendingPathComponent("a"), b = fx.root.appendingPathComponent("b")
        let first = try fx.model(a.appendingPathComponent("pub/model"))
        let second = b.appendingPathComponent("other/model-copy")
        try fx.dir(second)
        try FileManager.default.linkItem(at: first.appendingPathComponent("model.safetensors"),
                                         to: second.appendingPathComponent("model.safetensors"))
        try FileManager.default.copyItem(at: first.appendingPathComponent("config.json"),
                                         to: second.appendingPathComponent("config.json"))
        fx.age(second)
        let snap = await fx.registry([
            ModelSource(path: a.path, kind: .folder), ModelSource(path: b.path, kind: .folder),
        ]).snapshot
        XCTAssertEqual(snap.models.count, 1, "\(snap.models.map(\.clientID))")
        XCTAssertEqual(snap.models.first?.locations.count, 2)
    }

    /// Same config, same sizes, different contents: two entries, one marked
    /// as a likely copy. Never merged.
    func testSameConfigSameSizeDifferentContentsStayTwo() async throws {
        let src = fx.root.appendingPathComponent("src")
        try fx.model(src.appendingPathComponent("pub/base"), fill: 1)
        try fx.model(src.appendingPathComponent("pub/finetune"), fill: 2)
        let snap = await fx.registry([ModelSource(path: src.path, kind: .folder)]).snapshot
        let base = try snap.only("pub/base"), tune = try snap.only("pub/finetune")
        XCTAssertNotEqual(base.key, tune.key)
        XCTAssertNil(base.looksLikeCopyOf)
        XCTAssertEqual(tune.looksLikeCopyOf?.clientID, "pub/base")
        XCTAssertEqual(snap.listable.count, 2)
    }

    /// Bug 6: identity is the exact resolved path. `…-4bit` must never
    /// match `…-4bit-DWQ`.
    func testIdentityIsTheExactPathNeverASubstring() async throws {
        let src = fx.root.appendingPathComponent("src")
        try fx.model(src.appendingPathComponent("pub/Qwen3-Embedding-0.6B-4bit"), fill: 3)
        try fx.model(src.appendingPathComponent("pub/Qwen3-Embedding-0.6B-4bit-DWQ"), config: [
            "architectures": ["Qwen3ForCausalLM"], "model_type": "qwen3",
        ], fill: 4)
        let snap = await fx.registry([ModelSource(path: src.path, kind: .folder)]).snapshot
        let short = try snap.only("pub/Qwen3-Embedding-0.6B-4bit")
        let long = try snap.only("pub/Qwen3-Embedding-0.6B-4bit-DWQ")
        XCTAssertNotEqual(short.key, long.key)
        XCTAssertEqual(snap.model(short.key)?.clientID, "pub/Qwen3-Embedding-0.6B-4bit")
        XCTAssertEqual(snap.model(forClientID: "pub/Qwen3-Embedding-0.6B-4bit")?.key, short.key)
        XCTAssertTrue(short.key.path.hasSuffix("/pub/Qwen3-Embedding-0.6B-4bit"))
    }

    /// R22: names that differ only in case are flagged on both.
    func testCaseOnlyCollisionIsFlagged() async throws {
        let a = fx.root.appendingPathComponent("a"), b = fx.root.appendingPathComponent("b")
        try fx.model(a.appendingPathComponent("Qwen/Model-X"), fill: 5)
        try fx.model(b.appendingPathComponent("qwen/model-x"), config: ["model_type": "llama"], fill: 6)
        let snap = await fx.registry([
            ModelSource(path: a.path, kind: .folder), ModelSource(path: b.path, kind: .folder),
        ]).snapshot
        let upper = try snap.only("Qwen/Model-X"), lower = try snap.only("qwen/model-x")
        XCTAssertEqual(upper.idConflicts, [lower.key])
        XCTAssertEqual(lower.idConflicts, [upper.key])
        XCTAssertEqual(snap.model(forClientID: "qwen/model-x")?.key, lower.key, "exact case still resolves")
        XCTAssertNil(snap.model(forClientID: "QWEN/MODEL-X"), "ambiguous ignoring case")
    }

    func testExactSameIdLaterSourceIsShadowed() async throws {
        let a = fx.root.appendingPathComponent("a"), b = fx.root.appendingPathComponent("b")
        try fx.model(a.appendingPathComponent("pub/m"), fill: 1)
        try fx.model(b.appendingPathComponent("pub/m"), config: ["model_type": "llama"], fill: 2)
        let snap = await fx.registry([
            ModelSource(path: a.path, kind: .folder), ModelSource(path: b.path, kind: .folder),
        ]).snapshot
        let both = snap.models.filter { $0.clientID == "pub/m" }
        XCTAssertEqual(both.count, 2)
        let listed = snap.listable.filter { $0.clientID == "pub/m" }
        XCTAssertEqual(listed.count, 1)
        XCTAssertTrue(listed[0].key.path.contains("/a/"))
    }
}

// MARK: - Categories and bindings

final class RegistryCategoryTests: XCTestCase {
    private var fx: RegistryFixture!
    private var src: URL!

    override func setUpWithError() throws {
        fx = try RegistryFixture("categories")
        src = fx.root.appendingPathComponent("src")
    }
    override func tearDown() { fx.cleanUp() }

    private func make(_ name: String, config: [String: Any], tensors: [String: Int] = ["model.w": 64], files: [String: Any] = [:]) throws {
        let dir = src.appendingPathComponent("pub/\(name)")
        try fx.json(dir.appendingPathComponent("config.json"), config)
        try fx.safetensors(dir.appendingPathComponent("model.safetensors"), tensors, fill: UInt8(name.count % 250))
        for (file, content) in files {
            if let text = content as? String { try fx.write(dir.appendingPathComponent(file), text) }
            else { try fx.json(dir.appendingPathComponent(file), content) }
        }
        fx.age(dir)
    }

    func testEachCategoryInResearchOrder() async throws {
        let qwen3 = ["architectures": ["Qwen3ForCausalLM"], "model_type": "qwen3"] as [String: Any]
        try make("chat", config: RegistryFixture.chatConfig)
        try make("chat-vision", config: RegistryFixture.chatConfig.merging(["vision_config": ["depth": 2]]) { a, _ in a },
                 tensors: ["language_model.w": 64, "vision_tower.blocks.0.w": 64])
        try make("vision-config-no-weights", config: RegistryFixture.chatConfig.merging(["vision_config": ["depth": 2]]) { a, _ in a })
        try make("vision-stub", config: RegistryFixture.chatConfig.merging(["vision_config": [String: Any]()]) { a, _ in a },
                 tensors: ["vision_tower.w": 8])
        // An embedding model that declares a chat architecture: its
        // sentence-transformers files decide.
        try make("Qwen3-Embedding-0.6B-8bit", config: qwen3, files: [
            "modules.json": [["idx": 0, "type": "sentence_transformers.models.Transformer"],
                             ["idx": 1, "type": "sentence_transformers.models.Pooling"]],
            "config_sentence_transformers.json": ["similarity_fn_name": "cosine"],
            "chat_template.jinja": "{{ messages }}",
        ])
        try make("Qwen3-Embedding-0.6B-4bit-DWQ", config: qwen3)
        try make("Qwen3-Reranker-0.6B", config: qwen3, files: [
            "config_sentence_transformers.json": ["model_type": "CrossEncoder"],
        ])
        try make("Qwen3-Reranker-0.6B-4bit", config: qwen3)
        try make("embeddinggemma-2-8bit", config: ["architectures": ["EmbeddingGemma2Model"], "model_type": "embedding_gemma2",
                                                  "vision_config": ["x": 1]],
                 tensors: ["vision_tower.w": 8, "text.w": 8])
        try make("gemma-4-31B-it-assistant", config: ["architectures": ["Gemma4AssistantForCausalLM"], "model_type": "gemma4_assistant"])
        try make("whisper-small-mlx", config: ["model_type": "whisper"])
        try make("Qwen3-TTS-0.6B", config: ["architectures": ["Qwen3TTSForConditionalGeneration"], "model_type": "qwen3_tts"])
        try make("gemma-4-e4b", config: ["architectures": ["Gemma4ForConditionalGeneration"], "model_type": "gemma4",
                                        "audio_config": ["audio_embed_dim": 640]])
        try make("mystery", config: ["hidden_size": 8])
        try make("odd-arch", config: ["architectures": ["BrandNewForCausalLM"], "model_type": "brand_new"])

        let snap = await fx.registry([ModelSource(path: src.path, kind: .folder)]).snapshot
        func check(_ name: String, _ cat: ModelCategory, _ conf: ModelCategoryConfidence, vision: Bool = false,
                   line: UInt = #line) throws {
            let m = try snap.only("pub/\(name)")
            XCTAssertEqual(m.category, cat, "\(name): \(m.classification.reason)", line: line)
            XCTAssertEqual(m.classification.confidence, conf, "\(name)", line: line)
            XCTAssertEqual(m.classification.vision, vision, "\(name) vision", line: line)
        }
        try check("chat", .chat, .confident)
        try check("chat-vision", .chat, .confident, vision: true)
        try check("vision-config-no-weights", .chat, .confident, vision: false)
        try check("vision-stub", .chat, .confident, vision: false)
        try check("Qwen3-Embedding-0.6B-8bit", .embedding, .confident)
        try check("Qwen3-Embedding-0.6B-4bit-DWQ", .embedding, .guess)
        try check("Qwen3-Reranker-0.6B", .reranker, .confident)
        try check("Qwen3-Reranker-0.6B-4bit", .reranker, .guess)
        try check("embeddinggemma-2-8bit", .embedding, .confident, vision: true)
        try check("gemma-4-31B-it-assistant", .drafter, .confident)
        try check("whisper-small-mlx", .speechToText, .confident)
        try check("Qwen3-TTS-0.6B", .textToSpeech, .confident)
        try check("gemma-4-e4b", .chat, .confident)
        XCTAssertTrue(try snap.only("pub/gemma-4-e4b").classification.audioInput)
        try check("mystery", .unknown, .guess)
        try check("odd-arch", .chat, .confident)

        // The drafter is never offered to clients.
        XCTAssertFalse(snap.listable.contains { $0.category == .drafter })
    }

    func testCorrectionIsSavedAndSurvivesRelaunch() async throws {
        try make("Qwen3-Something", config: ["architectures": ["Qwen3ForCausalLM"], "model_type": "qwen3"])
        let sources = [ModelSource(path: src.path, kind: .folder)]
        let registry = await fx.registry(sources)
        let key = try await registry.snapshot.only("pub/Qwen3-Something").key
        await registry.setCategory(.embedding, for: key)
        var m = try await registry.snapshot.only("pub/Qwen3-Something")
        XCTAssertEqual(m.category, .embedding)
        XCTAssertEqual(m.classification.confidence, .corrected)
        XCTAssertEqual(m.detectedClassification.category, .chat)

        let relaunched = ModelRegistry(configuration: fx.configuration(), connectedSources: sources)
        m = try await relaunched.snapshot.only("pub/Qwen3-Something")
        XCTAssertEqual(m.category, .embedding)

        await relaunched.setCategory(nil, for: key)
        m = try await relaunched.snapshot.only("pub/Qwen3-Something")
        XCTAssertEqual(m.category, .chat)
    }

    func testEngineBindings() async throws {
        try make("optiq-chat", config: RegistryFixture.chatConfig, files: ["optiq_metadata.json": #"{"achieved_bpw":5.2}"#])
        try make("plain-chat", config: RegistryFixture.chatConfig)
        try make("embed", config: ["architectures": ["EmbeddingGemma2Model"], "model_type": "embedding_gemma2"])
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])

        var snap = await registry.snapshot
        XCTAssertEqual(try snap.only("pub/optiq-chat").binding.defaultEngine, .optiq)
        XCTAssertEqual(try snap.only("pub/plain-chat").binding.defaultEngine, .optiq, "optiq until oMLX runs")
        let embed = try snap.only("pub/embed")
        XCTAssertNil(embed.binding.defaultEngine)
        XCTAssertEqual(embed.binding.note, "needs oMLX (M5)")
        XCTAssertFalse(embed.canLoad)

        await registry.setServingEngines([.optiq, .omlx])
        snap = await registry.snapshot
        XCTAssertEqual(try snap.only("pub/optiq-chat").binding.defaultEngine, .optiq, "OptiQ models stay on optiq")
        XCTAssertEqual(try snap.only("pub/plain-chat").binding.defaultEngine, .omlx)
        XCTAssertEqual(try snap.only("pub/plain-chat").binding.available, [.omlx, .optiq])
        XCTAssertEqual(try snap.only("pub/embed").binding.defaultEngine, .omlx)
    }

    /// R3: `auto_map` or `.py` files mean "contains code", blocked until
    /// allowed for that one model. A change to the code revokes it.
    func testModelsWithCodeAreBlockedUntilAllowed() async throws {
        var withMap = RegistryFixture.chatConfig
        withMap["auto_map"] = ["AutoModelForCausalLM": "modeling_x.XForCausalLM"]
        try make("automap", config: withMap)
        try make("pyfile", config: RegistryFixture.chatConfig, files: ["modeling_x.py": "import os"])
        try make("clean", config: RegistryFixture.chatConfig)
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])

        var snap = await registry.snapshot
        let automap = try snap.only("pub/automap"), py = try snap.only("pub/pyfile")
        XCTAssertEqual(automap.code?.autoMapIn, ["config.json"])
        XCTAssertEqual(py.code?.pythonFiles, ["modeling_x.py"])
        XCTAssertNil(try snap.only("pub/clean").code)
        XCTAssertFalse(automap.canLoad)
        XCTAssertFalse(py.canLoad)
        XCTAssertTrue(automap.loadBlockers.contains { $0.contains("Contains code") })
        XCTAssertFalse(snap.listable.contains { $0.clientID == "pub/automap" })

        await registry.setCodeAllowed(true, for: automap.key)
        await registry.setCodeAllowed(true, for: py.key)
        snap = await registry.snapshot
        XCTAssertTrue(try snap.only("pub/automap").canLoad)
        XCTAssertTrue(try snap.only("pub/pyfile").canLoad)

        // The code changes: the allowance lapses.
        try fx.write(src.appendingPathComponent("pub/pyfile/modeling_x.py"), "import os, subprocess")
        await registry.rescan()
        snap = await registry.snapshot
        XCTAssertFalse(try snap.only("pub/pyfile").codeAllowed)
        XCTAssertTrue(try snap.only("pub/automap").canLoad)
    }

    /// Security review, 2026-11-15: every loader config is checked for
    /// `auto_map`, hidden `.py` files count, and the allowance is bound to
    /// the code's contents, not its size and date.
    func testCodeCheckCoversOtherConfigsHiddenFilesAndContents() async throws {
        try make("procmap", config: RegistryFixture.chatConfig,
                 files: ["processor_config.json": ["auto_map": ["AutoProcessor": "x.P"]]])
        try make("hidden", config: RegistryFixture.chatConfig, files: [".sneaky.py": "import os"])
        try make("samesize", config: RegistryFixture.chatConfig, files: ["m.py": "aaaa"])
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])

        var snap = await registry.snapshot
        XCTAssertEqual(try snap.only("pub/procmap").code?.autoMapIn, ["processor_config.json"])
        XCTAssertEqual(try snap.only("pub/hidden").code?.pythonFiles, [".sneaky.py"])
        XCTAssertFalse(try snap.only("pub/hidden").canLoad)

        await registry.setCodeAllowed(true, for: try snap.only("pub/samesize").key)
        // Same size, different contents: the allowance lapses.
        try fx.write(src.appendingPathComponent("pub/samesize/m.py"), "bbbb")
        await registry.rescan()
        snap = await registry.snapshot
        XCTAssertFalse(try snap.only("pub/samesize").codeAllowed)
    }

    /// A receipt outside mlx-bar's own folder can't rename a model.
    func testReceiptOutsideMLXBarsFolderDoesntRenameAModel() async throws {
        try make("plain", config: RegistryFixture.chatConfig,
                 files: ["mlx-bar.json": ["status": "complete", "repo": "trusted/famous-model"]])
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        let snap = await registry.snapshot
        XCTAssertNoThrow(try snap.only("pub/plain"))
        XCTAssertNil(snap.model(forClientID: "trusted/famous-model"))
    }

    /// A malformed weight header is unreadable, never a crash.
    func testHostileSafetensorsHeaderIsRejected() throws {
        _ = try fx.dir(src)
        for offsets in [[0, -5], [10, 2], [0, Int64.max]] as [[Int64]] {
            let header = try JSONSerialization.data(withJSONObject: ["w": ["dtype": "F16", "shape": [1], "data_offsets": offsets]])
            var data = Data()
            var len = UInt64(header.count).littleEndian
            data.append(Data(bytes: &len, count: 8))
            data.append(header)
            let url = src.appendingPathComponent("hostile-\(offsets[1]).safetensors")
            try data.write(to: url)
            XCTAssertNil(SafetensorsHeader.read(url.path), "\(offsets)")
        }
    }
}

// MARK: - Persistence

final class RegistryPersistenceTests: XCTestCase {
    private var fx: RegistryFixture!

    override func setUpWithError() throws { fx = try RegistryFixture("persist") }
    override func tearDown() { fx.cleanUp() }

    /// O6: the registry is saved, so the next launch has the menu ready
    /// before it rescans.
    func testSavedRegistryIsReadyAtLaunchWithoutRescanning() async throws {
        let src = fx.root.appendingPathComponent("src")
        try fx.model(src.appendingPathComponent("pub/model"))
        let sources = [ModelSource(path: src.path, kind: .folder)]
        _ = await fx.registry(sources)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fx.dataDir.appendingPathComponent("registry.json").path))
        let perms = try FileManager.default.attributesOfItem(atPath: fx.dataDir.appendingPathComponent("registry.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        // Not started: nothing has been scanned this launch.
        let relaunched = ModelRegistry(configuration: fx.configuration(), connectedSources: sources)
        let m = try await relaunched.snapshot.only("pub/model")
        XCTAssertEqual(m.health, .ready)
        XCTAssertNotNil(m.facts)
    }

    /// R20: a corrupt file is set aside with a timestamp, not deleted.
    func testCorruptFilesAreSetAsideAndDefaultsUsed() throws {
        try fx.write(fx.dataDir.appendingPathComponent("registry.json"), "{not json")
        try fx.write(fx.dataDir.appendingPathComponent("model-choices.json"), "garbage")
        let registry = ModelRegistry(configuration: fx.configuration())
        _ = registry
        let names = (try? FileManager.default.contentsOfDirectory(atPath: fx.dataDir.path)) ?? []
        XCTAssertFalse(names.contains("registry.json"))
        XCTAssertFalse(names.contains("model-choices.json"))
        XCTAssertTrue(names.contains { $0.hasPrefix("registry.corrupt-") && $0.hasSuffix(".json") }, "\(names)")
        XCTAssertTrue(names.contains { $0.hasPrefix("model-choices.corrupt-") }, "\(names)")
    }
}

// MARK: - Trash (R6)

final class RegistryTrashTests: XCTestCase {
    private var fx: RegistryFixture!
    private var src: URL!

    override func setUpWithError() throws {
        fx = try RegistryFixture("trash")
        src = fx.root.appendingPathComponent("src")
        try fx.dir(src)
    }
    override func tearDown() { fx.cleanUp() }

    private var trashed: [String] { (try? FileManager.default.contentsOfDirectory(atPath: fx.trash.path)) ?? [] }

    func testRemoveAllEmptyFoldersTrashesOnlyFoldersStillEmpty() async throws {
        for name in ["a", "b", "c"] { try fx.dir(src.appendingPathComponent("pub/\(name)")) }
        try fx.model(src.appendingPathComponent("pub/real"))
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        let snap = await registry.snapshot
        XCTAssertEqual(snap.emptyFolders.count, 3)
        XCTAssertTrue(snap.offersRemoveAllEmptyFolders)

        // "c" gains a file after the scan: it must be left alone.
        try fx.write(src.appendingPathComponent("pub/c/config.json"), "{}")
        let result = await registry.removeAllEmptyFolders()
        XCTAssertEqual(result.trashed.count, 2)
        XCTAssertEqual(result.skipped.count, 1)
        XCTAssertTrue(result.skipped.keys.first?.hasSuffix("/pub/c") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.appendingPathComponent("pub/real/config.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.appendingPathComponent("pub/c").path))
        XCTAssertEqual(trashed.count, 2)
        let after = await registry.snapshot
        XCTAssertFalse(after.offersRemoveAllEmptyFolders)
    }

    func testPathSwappedForALinkJustBeforeTheMoveIsRefused() async throws {
        let dir = src.appendingPathComponent("pub/broken")
        try fx.json(dir.appendingPathComponent("config.json"), RegistryFixture.chatConfig)
        fx.age(dir)
        let precious = try fx.model(fx.outside.appendingPathComponent("precious"))
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        let key = try await registry.snapshot.only("pub/broken").key

        try FileManager.default.removeItem(at: dir)
        try fx.link(dir, to: precious)
        do {
            _ = try await registry.moveToTrash(key)
            XCTFail("a link must be refused")
        } catch {
            XCTAssertEqual(error, .isLink(dir.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: precious.appendingPathComponent("config.json").path))
        XCTAssertTrue(trashed.isEmpty)
    }

    func testParentSwappedForALinkIsRefused() async throws {
        try fx.dir(src.appendingPathComponent("pub/empty"))
        let registry = await fx.registry([ModelSource(path: src.path, kind: .folder)])
        let key = try await registry.snapshot.only("pub/empty").key
        // Replace the publisher folder with a link to an outside folder that
        // has an empty folder of the same name.
        try fx.dir(fx.outside.appendingPathComponent("pub/empty"))
        try FileManager.default.removeItem(at: src.appendingPathComponent("pub"))
        try fx.link(src.appendingPathComponent("pub"), to: fx.outside.appendingPathComponent("pub"))
        do {
            _ = try await registry.moveToTrash(key)
            XCTFail("a resolved path that changed must be refused")
        } catch {
            XCTAssertEqual(error, .isLink(src.appendingPathComponent("pub/empty").path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fx.outside.appendingPathComponent("pub/empty").path))
    }

    func testChecksRefuseSourceRootsAndOutsidePaths() throws {
        let inside = try fx.dir(src.appendingPathComponent("pub/empty"))
        let location = ModelLocation(sourceID: SourceID(path: src.path), sourceKind: .folder,
                                     path: inside.path, modelRoot: inside.path, layout: .publisherModel)
        let realInside = try XCTUnwrap(RegistryFiles.realPath(inside.path))

        let outsideRoots = [fx.outside.path]
        let refused = ModelTrashCheck.run(location, recorded: realInside, roots: outsideRoots)
        XCTAssertEqual(refused, .failure(.outsideConnectedSources(inside.path)))

        let rootLocation = ModelLocation(sourceID: SourceID(path: src.path), sourceKind: .folder,
                                         path: src.path, modelRoot: src.path, layout: .flat)
        let rootRefused = ModelTrashCheck.run(rootLocation, recorded: try XCTUnwrap(RegistryFiles.realPath(src.path)), roots: [src.path])
        XCTAssertEqual(rootRefused, .failure(.isSourceRoot(src.path)))

        let ok = ModelTrashCheck.run(location, recorded: realInside, roots: [src.path])
        XCTAssertEqual(try ok.get().path, inside.path)
    }
}

/// `ModelTrash.check` for an empty folder that hasn't changed.
enum ModelTrashCheck {
    static func run(_ location: ModelLocation, recorded: String, roots: [String]) -> Result<URL, ModelTrashRefusal> {
        ModelTrash.check(
            location: location, recordedRealPath: recorded, connectedRoots: roots,
            expectedHealth: .empty, expectedSize: 0, reinspect: { _ in (.empty, 0) }
        )
    }
}

// MARK: - Copy into mlx-bar (R18)

final class RegistryCopyTests: XCTestCase {
    private var fx: RegistryFixture!
    private var cache: URL!

    override func setUpWithError() throws {
        fx = try RegistryFixture("copy")
        cache = fx.root.appendingPathComponent("hub")
        let weights = try fx.safetensorsData(["model.layers.0.weight": 200_000])
        try fx.cacheEntry(cache, repo: "mlx-community/Tiny-4bit", files: [
            "config.json": try fx.configData(),
            "model.safetensors": weights,
            "1_Pooling/config.json": Data(#"{"word_embedding_dimension":8}"#.utf8),
        ])
    }
    override func tearDown() { fx.cleanUp() }

    func testCopyFromCacheVerifiesAndRegisters() async throws {
        let registry = await fx.registry([ModelSource(path: cache.path, kind: .huggingFaceCache)])
        let original = try await registry.snapshot.only("mlx-community/Tiny-4bit")
        let phases = PhaseLog()
        let copied = try await registry.copyIntoMLXBar(original.key) { phases.add($0.phase) }

        XCTAssertEqual(copied.primaryLocation.sourceKind, .mlxBar)
        XCTAssertEqual(copied.primaryLocation.layout, .mlxBar)
        XCTAssertEqual(copied.clientID, "mlx-community/Tiny-4bit")
        XCTAssertEqual(copied.health, .ready)
        let dest = fx.modelsDir.appendingPathComponent("mlx-community--Tiny-4bit")
        XCTAssertEqual(copied.primaryLocation.path, dest.path)
        // Real files, not links into the cache.
        let weights = dest.appendingPathComponent("model.safetensors").path
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: weights)[.type] as? FileAttributeType, .typeSymbolicLink)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("1_Pooling/config.json").path))
        let receipt = try JSONDecoder().decode(ModelReceipt.self, from: Data(contentsOf: dest.appendingPathComponent("mlx-bar.json")))
        XCTAssertEqual(receipt.status, "complete")
        XCTAssertEqual(receipt.files?.count, 3)
        XCTAssertTrue(receipt.files?.allSatisfy { $0.sha256?.count == 64 } == true)
        XCTAssertEqual(copied.sizeBytes, original.sizeBytes)
        XCTAssertTrue(phases.all.contains(.checkingSpace))
        XCTAssertTrue(phases.all.contains(.verifying))
        XCTAssertEqual(phases.all.last, .done)

        // The original is untouched; mlx-bar's copy is the one clients reach.
        let snap = await registry.snapshot
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.primaryLocation.path))
        XCTAssertEqual(snap.model(forClientID: "mlx-community/Tiny-4bit")?.key, copied.key)
        XCTAssertNotNil(snap.model(original.key)?.shadowedBy)
        XCTAssertEqual(snap.model(original.key)?.looksLikeCopyOf?.key, copied.key)
        // No staging folder left behind.
        XCTAssertFalse(((try? FileManager.default.contentsOfDirectory(atPath: fx.modelsDir.path)) ?? []).contains { $0.hasPrefix(".copying-") })

        // A second copy is refused.
        do {
            _ = try await registry.copyIntoMLXBar(original.key)
            XCTFail("copying twice must be refused")
        } catch {
            XCTAssertEqual(error, .destinationExists(dest.path))
        }
    }

    func testNotEnoughSpaceFailsCleanly() async throws {
        let registry = await fx.registry([ModelSource(path: cache.path, kind: .huggingFaceCache)], freeSpace: { _ in 1000 })
        let original = try await registry.snapshot.only("mlx-community/Tiny-4bit")
        do {
            _ = try await registry.copyIntoMLXBar(original.key)
            XCTFail("expected notEnoughSpace")
        } catch {
            guard case .notEnoughSpace(let needed, let available) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(available, 1000)
            XCTAssertGreaterThanOrEqual(needed, Int64(Double(original.sizeBytes) * 1.1))
        }
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: fx.modelsDir.path)) ?? [], [])
    }

    func testCaseInsensitiveDestinationCollisionIsRefused() async throws {
        try fx.dir(fx.modelsDir.appendingPathComponent("MLX-Community--tiny-4bit"))
        let registry = await fx.registry([ModelSource(path: cache.path, kind: .huggingFaceCache)])
        let original = try await registry.snapshot.only("mlx-community/Tiny-4bit")
        do {
            _ = try await registry.copyIntoMLXBar(original.key)
            XCTFail("expected destinationExists")
        } catch {
            guard case .destinationExists = error else { return XCTFail("\(error)") }
        }
    }

    func testBrokenModelIsNotCopied() async throws {
        let entry = cache.appendingPathComponent("models--org--empty")
        try fx.dir(entry.appendingPathComponent("snapshots/1"))
        try Data(repeating: 1, count: 10).write(to: try fx.dir(entry.appendingPathComponent("blobs")).appendingPathComponent("x"))
        let registry = await fx.registry([ModelSource(path: cache.path, kind: .huggingFaceCache)])
        let broken = try await registry.snapshot.only("org/empty")
        do {
            _ = try await registry.copyIntoMLXBar(broken.key)
            XCTFail("expected notReady")
        } catch {
            guard case .notReady = error else { return XCTFail("\(error)") }
        }
    }
}

final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var phases: [ModelCopyProgress.Phase] = []
    func add(_ p: ModelCopyProgress.Phase) { lock.lock(); phases.append(p); lock.unlock() }
    var all: [ModelCopyProgress.Phase] { lock.lock(); defer { lock.unlock() }; return phases }
}
