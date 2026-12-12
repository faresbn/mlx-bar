// SPDX-License-Identifier: Apache-2.0
//
// Unit tests for the decisions this app makes before it touches a process:
// which folders count as models, which flags a model earns, and how the
// config is stored.

import MLXBarCore
import XCTest
@testable import MLXBar

final class ModelDiscoveryTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = TestTemp.dir
            .appendingPathComponent("mlxbar-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes a model directory. `files` are created empty unless a size is
    /// given, so shard-size arithmetic can be asserted.
    @discardableResult
    private func makeModel(
        publisher: String,
        name: String,
        config: String? = #"{"model_type":"qwen3","quantization":{"bits":4,"group_size":64},"max_position_embeddings":32768}"#,
        files: [String: Int] = ["model.safetensors": 1024]
    ) throws -> URL {
        let dir = root.appendingPathComponent(publisher).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let config {
            try config.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        }
        for (file, size) in files {
            let data = Data(repeating: 0, count: size)
            try data.write(to: dir.appendingPathComponent(file))
        }
        return dir
    }

    func testFindsModelAndReadsConfig() throws {
        try makeModel(publisher: "mlx-community", name: "Qwen3.5-9B-OptiQ-4bit")

        let found = ModelDiscovery.scan(root: root)

        XCTAssertEqual(found.count, 1)
        let model = try XCTUnwrap(found.first)
        XCTAssertEqual(model.id, "mlx-community/Qwen3.5-9B-OptiQ-4bit")
        XCTAssertEqual(model.publisher, "mlx-community")
        XCTAssertEqual(model.modelType, "qwen3")
        XCTAssertEqual(model.quant.scalarBits, 4)
        XCTAssertEqual(model.nativeContext, 32768)
        XCTAssertEqual(model.contextLabel, "32k ctx")
    }

    func testSkipsDirectoryWithoutConfig() throws {
        try makeModel(publisher: "pub", name: "no-config", config: nil)
        XCTAssertTrue(ModelDiscovery.scan(root: root).isEmpty)
    }

    func testSkipsDirectoryWithoutWeights() throws {
        try makeModel(publisher: "pub", name: "no-weights", files: [:])
        XCTAssertTrue(ModelDiscovery.scan(root: root).isEmpty)
    }

    func testDetectsSidecars() throws {
        try makeModel(publisher: "pub", name: "full", files: [
            "model.safetensors": 10,
            "mtp.safetensors": 10,
            "optiq_vision.safetensors": 10,
        ])
        let dir = root.appendingPathComponent("pub/full")
        try #"[{"layer_idx":0,"bits":4,"group_size":64}]"#
            .write(to: dir.appendingPathComponent("kv_config.json"), atomically: true, encoding: .utf8)
        try "{}".write(to: dir.appendingPathComponent("optiq_metadata.json"), atomically: true, encoding: .utf8)

        let model = try XCTUnwrap(ModelDiscovery.scan(root: root).first)
        XCTAssertTrue(model.hasMTP)
        XCTAssertTrue(model.hasKVConfig)
        XCTAssertTrue(model.hasVision)
        XCTAssertTrue(model.isOptiQ)
    }

    /// The MTP head and vision tower are weights, but reporting them as part
    /// of the model's size would overstate what the base model costs.
    func testWeightsSizeExcludesSidecars() throws {
        try makeModel(publisher: "pub", name: "sharded", files: [
            "model-00001-of-00002.safetensors": 1000,
            "model-00002-of-00002.safetensors": 500,
            "mtp.safetensors": 9999,
            "optiq_vision.safetensors": 9999,
        ])
        let model = try XCTUnwrap(ModelDiscovery.scan(root: root).first)
        XCTAssertEqual(model.weightsBytes, 1500)
    }

    func testScanIsSortedAndSpansPublishers() throws {
        try makeModel(publisher: "zeta", name: "b-model")
        try makeModel(publisher: "alpha", name: "a-model")

        let ids = ModelDiscovery.scan(root: root).map(\.id)
        XCTAssertEqual(ids, ["alpha/a-model", "zeta/b-model"])
    }

    func testMissingRootYieldsNothingRatherThanCrashing() {
        let missing = root.appendingPathComponent("does-not-exist")
        XCTAssertTrue(ModelDiscovery.scan(root: missing).isEmpty)
    }

    // MARK: Signature

    /// The signature gates the scan that runs on every menu open, so a change
    /// it fails to notice is a model that never appears in the menu.
    func testSignatureChangesWhenAPublisherIsAdded() throws {
        try makeModel(publisher: "alpha", name: "one")
        let before = ModelDiscovery.signature(root: root)

        try makeModel(publisher: "beta", name: "two")
        XCTAssertNotEqual(ModelDiscovery.signature(root: root), before)
    }

    /// The case a root-only mtime check would miss: a new model dropped under
    /// a publisher that already exists doesn't touch the root's mtime.
    func testSignatureChangesWhenAModelIsAddedUnderAnExistingPublisher() throws {
        try makeModel(publisher: "alpha", name: "one")
        let before = ModelDiscovery.signature(root: root)

        try makeModel(publisher: "alpha", name: "two")
        XCTAssertNotEqual(
            ModelDiscovery.signature(root: root), before,
            "a model added under an existing publisher was not noticed"
        )
    }

    func testSignatureIsStableWhenNothingChanges() throws {
        try makeModel(publisher: "alpha", name: "one")
        XCTAssertEqual(
            ModelDiscovery.signature(root: root),
            ModelDiscovery.signature(root: root)
        )
    }

    func testSignatureOnMissingRootDoesNotCrash() {
        let missing = root.appendingPathComponent("nope")
        XCTAssertFalse(ModelDiscovery.signature(root: missing).isEmpty)
    }
}

// MARK: - Launch plan

final class LaunchPlanTests: XCTestCase {
    private func model(
        id: String = "pub/model",
        hasMTP: Bool = false,
        hasKVConfig: Bool = false,
        experts: Int? = nil
    ) -> DiscoveredModel {
        DiscoveredModel(
            id: id,
            publisher: "pub",
            name: "model",
            path: URL(fileURLWithPath: "/models/pub/model"),
            weightsBytes: 1,
            hasMTP: hasMTP,
            kvPlan: hasKVConfig ? KVPlanProfile(
                path: URL(fileURLWithPath: "/models/pub/model/kv_config.json"),
                layerCount: 8,
                averageBits: 5.0,
                histogram: [4: 6, 8: 2]
            ) : nil,
            moe: experts.map { MoEProfile(experts: $0, activePerToken: nil) },
            hasVision: false,
            audio: .absent,
            template: .none,
            isOptiQ: true,
            quant: QuantProfile(
                scalarBits: 4, targetBPW: 5.0, achievedBPW: 5.209,
                highBitLayers: 132, lowBitLayers: 116, baseModel: "Qwen/Qwen3.5-9B"
            ),
            attention: .unknown,
            modelType: "qwen3",
            nativeContext: 32768
        )
    }

    private func plan(_ m: DiscoveredModel, _ ov: ModelOverride = .empty, port: Int = 54321, cap: Int = 16384) -> LaunchPlan {
        LaunchPlan.make(for: m, override: ov, port: port, contextCap: cap)
    }

    /// The fixed flags mlx-bar always sets (plan §5, M3), in order. The
    /// engine key is never an argument (R2).
    func testBaseInvocation() {
        XCTAssertEqual(plan(model()).arguments, [
            "serve",
            "--model", "/models/pub/model",
            "--host", "127.0.0.1",
            "--port", "54321",
            "--single-model",
            "--on-generation-death", "exit",
            "--max-concurrent", "1",
            "--max-context", "16384",
        ])
    }

    func testFixedFlagsAreExplained() {
        let why = plan(model()).rationale
        for flag in ["--host", "--single-model", "--on-generation-death", "--max-concurrent", "--max-context 16384"] {
            XCTAssertTrue(why.contains { $0.contains(flag) }, "no reason given for \(flag)")
        }
    }

    func testAutoDerivesMTPAndKVFromSidecars() {
        let p = plan(model(hasMTP: true, hasKVConfig: true))
        XCTAssertTrue(p.arguments.contains("--mtp"))
        XCTAssertTrue(hasPair(p.arguments, "--kv-config", "/models/pub/model/kv_config.json"))
        XCTAssertTrue(p.rationale.contains { $0.contains("--mtp") })
        XCTAssertTrue(p.rationale.contains { $0.contains("--kv-config") })
    }

    func testDoesNotDeriveFlagsWithoutSidecars() {
        let p = plan(model())
        XCTAssertFalse(p.arguments.contains("--mtp"))
        XCTAssertFalse(p.arguments.contains("--kv-config"))
    }

    /// nil means auto, false means the user said no.
    func testExplicitOffSuppressesAutoDerivedFlag() {
        let p = plan(model(hasMTP: true, hasKVConfig: true), ModelOverride(mtp: false, kvConfig: false))
        XCTAssertFalse(p.arguments.contains("--mtp"))
        XCTAssertFalse(p.arguments.contains("--kv-config"))
        XCTAssertTrue(p.rationale.contains { $0.contains("switched off") })
    }

    /// Asking for MTP on a model with no head would fail at load. Say so
    /// instead.
    func testMTPRequestedWithoutHeadIsLeftOffAndExplained() {
        let p = plan(model(hasMTP: false), ModelOverride(mtp: true))
        XCTAssertFalse(p.arguments.contains("--mtp"))
        XCTAssertTrue(p.rationale.contains { $0.contains("no MTP head") })
    }

    func testMTPDepthOnlyWithMTP() {
        XCTAssertTrue(hasPair(plan(model(hasMTP: true), ModelOverride(mtpDepth: 3)).arguments, "--mtp-depth", "3"))
        XCTAssertFalse(plan(model(hasMTP: false), ModelOverride(mtpDepth: 3)).arguments.contains("--mtp-depth"))
    }

    /// `--drafter` and `--mtp` are mutually exclusive in OptiQ.
    func testUserDrafterSuppressesAutoMTP() {
        let p = plan(model(hasMTP: true), ModelOverride(extraArgs: ["--drafter", "some/drafter"]))
        XCTAssertFalse(p.arguments.contains("--mtp"))
        XCTAssertTrue(hasPair(p.arguments, "--drafter", "some/drafter"))
    }

    /// The old per-model overrides for idle timeout, concurrency and context
    /// are no longer passed: mlx-bar owns those now.
    func testOldOverridesAreNoLongerEmitted() {
        let p = plan(model(), ModelOverride(maxContext: "65536", idleTimeout: 600, maxConcurrent: 4))
        XCTAssertFalse(p.arguments.contains("--idle-timeout"))
        XCTAssertEqual(p.arguments.filter { $0 == "--max-concurrent" }.count, 1)
        XCTAssertTrue(hasPair(p.arguments, "--max-concurrent", "1"))
        XCTAssertEqual(p.arguments.filter { $0 == "--max-context" }.count, 1)
        XCTAssertTrue(hasPair(p.arguments, "--max-context", "16384"), "the cap comes from the memory ledger, not the override")
    }

    func testContextScale() {
        XCTAssertTrue(hasPair(plan(model(), ModelOverride(contextScale: 6.25)).arguments, "--context-scale", "6.25"))
        XCTAssertTrue(hasPair(plan(model(), ModelOverride(contextScale: 2)).arguments, "--context-scale", "2"))
        XCTAssertFalse(plan(model(), ModelOverride(contextScale: 1)).arguments.contains("--context-scale"))
    }

    /// Extra arguments can't override a fixed flag, in either spelling, and
    /// the value that followed it is dropped too.
    func testExtraArgumentsCantOverrideFixedFlags() {
        let extra = ["--host", "0.0.0.0", "--port=9999", "--max-concurrent", "8", "--idle-timeout", "5",
                     "--api-key", "leak", "--single-model", "--temp", "0.7"]
        let p = plan(model(), ModelOverride(extraArgs: extra))
        XCTAssertTrue(hasPair(p.arguments, "--host", "127.0.0.1"))
        XCTAssertFalse(p.arguments.contains("0.0.0.0"))
        XCTAssertFalse(p.arguments.contains("--port=9999"))
        XCTAssertFalse(p.arguments.contains("8"))
        XCTAssertFalse(p.arguments.contains("--idle-timeout"))
        XCTAssertFalse(p.arguments.contains("--api-key"))
        XCTAssertFalse(p.arguments.contains("leak"))
        XCTAssertEqual(p.arguments.filter { $0 == "--single-model" }.count, 1)
        XCTAssertTrue(hasPair(p.arguments, "--temp", "0.7"), "harmless extras pass through")
        XCTAssertTrue(p.rationale.contains { $0.contains("--host in extra arguments is ignored") })
    }

    func testPortChangeProducesADifferentPlan() {
        XCTAssertNotEqual(plan(model(), port: 50001), plan(model(), port: 50002))
    }

    /// `--stream-experts` only for a model with experts, and it takes a value
    /// (optiq 0.8.2: auto, on or off).
    func testStreamExpertsOnlyEmittedForMoEModels() {
        let ov = ModelOverride(streamExperts: "on")
        XCTAssertFalse(plan(model(experts: nil), ov).arguments.contains("--stream-experts"))
        XCTAssertTrue(hasPair(plan(model(experts: 128), ov).arguments, "--stream-experts", "on"))
    }

    func testStreamExpertsTakesAValueAndAcceptsTheOldSpellings() {
        XCTAssertTrue(hasPair(plan(model(experts: 128), ModelOverride(streamExperts: "always")).arguments, "--stream-experts", "on"))
        XCTAssertTrue(hasPair(plan(model(experts: 128), ModelOverride(streamExperts: "never")).arguments, "--stream-experts", "off"))
        XCTAssertTrue(hasPair(plan(model(experts: 128), ModelOverride(streamExperts: "off")).arguments, "--stream-experts", "off"))
        XCTAssertFalse(plan(model(experts: 128), ModelOverride(streamExperts: "never")).arguments.contains("--no-stream-experts"))
    }

    /// Auto is OptiQ's own decision: emitting anything would override it.
    func testStreamExpertsAutoEmitsNoFlag() {
        let p = plan(model(experts: 128))
        XCTAssertFalse(p.arguments.contains("--stream-experts"))
        XCTAssertTrue(p.rationale.contains { $0.contains("128 experts") })
    }

    func testKVRationaleReportsPlanShape() {
        XCTAssertTrue(plan(model(hasKVConfig: true)).rationale.contains { $0.contains("8 layers") && $0.contains("5.00 bits") })
    }

    /// A model with no plan says so: a 16-bit cache is a real memory cost.
    func testMissingKVPlanIsExplained() {
        XCTAssertTrue(plan(model(hasKVConfig: false)).rationale.contains { $0.contains("16-bit") })
    }

    /// Every flag mlx-bar passes is one the install check confirms (R30).
    func testEveryFlagComesFromTheCheckedList() {
        let p = plan(model(hasMTP: true, hasKVConfig: true, experts: 8), ModelOverride(mtpDepth: 2, streamExperts: "on"))
        let flags = p.arguments.filter { $0.hasPrefix("--") }
        XCTAssertEqual(Set(flags).subtracting(OptiqServeFlags.all), [])
    }

    private func hasPair(_ args: [String], _ flag: String, _ value: String) -> Bool {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return false }
        return args[idx + 1] == value
    }
}

// MARK: - Config

final class AppConfigTests: XCTestCase {
    private func tempURL(_ name: String) -> URL {
        TestTemp.dir.appendingPathComponent("mlxbar-\(name)-\(UUID().uuidString)")
    }

    func testDecodingToleratesMissingKeysAndIgnoresOptiQBarsOldOnes() throws {
        let json = Data(#"{"port": 9000, "bindAddress": "0.0.0.0", "keepServingOnQuit": true, "apiKey": "sk-optiq-x"}"#.utf8)
        let config = try JSONDecoder().decode(AppConfig.self, from: json)
        XCTAssertEqual(config.port, 9000)
        XCTAssertEqual(config.modelSources, [])
        XCTAssertEqual(config.idleUnloadMinutes, 30)
        XCTAssertTrue(config.askBeforeLoading)
        XCTAssertEqual(config.memoryReserveGB, 3)
    }

    func testSourcesRoundTrip() throws {
        var config = AppConfig.default
        config.modelSources = [ModelSource(path: "~/.lmstudio/models", kind: .lmStudio)]
        let data = try JSONEncoder().encode(config)
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: data), config)
    }

    func testFrontDoorIsThisMacOnly() {
        XCTAssertEqual(AppConfig.host, "127.0.0.1")
        XCTAssertEqual(AppConfig.default.openAIBaseURL, "http://127.0.0.1:8000/v1")
        XCTAssertEqual(AppConfig.default.baseURL, "http://127.0.0.1:8000")
    }

    func testTildeRoundTrip() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(AppPaths.expandTilde("~/x"), home + "/x")
        XCTAssertEqual(AppPaths.abbreviateTilde(home + "/x"), "~/x")
        XCTAssertEqual(AppPaths.expandTilde("/opt/x"), "/opt/x")
        // A sibling folder that merely shares the prefix isn't under home.
        XCTAssertEqual(AppPaths.abbreviateTilde(home + "2/x"), home + "2/x")
    }

    func testLogSlugIsFilesystemSafe() {
        XCTAssertEqual(AppPaths.slug("mlx-community/Qwen3.5-9B"), "mlx-community-Qwen3.5-9B")
    }

    /// An atomic write creates a fresh file with the default mode, so the
    /// owner-only mode has to be reapplied on every save (plan §11, R2).
    func testSavedConfigIsOwnerReadableOnly() throws {
        let url = tempURL("cfg").appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: url) }

        var config = AppConfig.default
        AppConfigStore.save(config, to: url)
        let perms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms.int16Value & 0o077, 0)

        config.port = 9999
        AppConfigStore.save(config, to: url)
        let perms2 = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(perms2.int16Value & 0o077, 0, "permissions lost on re-save")
    }

    func testMissingConfigLoadsDefaultsAndWritesNothing() {
        let url = tempURL("none").appendingPathExtension("json")
        XCTAssertEqual(AppConfigStore.load(from: url), .default)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// A corrupt file is set aside with a timestamp, never deleted, and
    /// defaults are used (plan §11, R20).
    func testCorruptConfigIsSetAsideNotDeleted() throws {
        let dir = tempURL("broken")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.json")
        let broken = "{ \"port\": 8000, BROKEN }"
        try Data(broken.utf8).write(to: url)

        XCTAssertEqual(AppConfigStore.load(from: url), .default)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(kept.count, 1)
        let aside = try XCTUnwrap(kept.first)
        XCTAssertTrue(aside.hasPrefix("config.corrupt-") && aside.hasSuffix(".json"), aside)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(aside), encoding: .utf8), broken)
    }

    /// The data folder and run/ are owner-only (plan §11, R2).
    func testDataFolderLayoutAndPermissions() throws {
        let dir = tempURL("data")
        let previous = ProcessInfo.processInfo.environment[AppPaths.dataDirEnvironmentKey]
        setenv(AppPaths.dataDirEnvironmentKey, dir.path, 1)
        defer {
            if let previous { setenv(AppPaths.dataDirEnvironmentKey, previous, 1) } else { unsetenv(AppPaths.dataDirEnvironmentKey) }
            try? FileManager.default.removeItem(at: dir)
        }
        XCTAssertEqual(AppPaths.baseDir.standardizedFileURL.path, dir.standardizedFileURL.path)
        try AppPaths.ensureLayout()
        for sub in ["logs", "engines", "models", "run"] {
            var isDir: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(sub).path, isDirectory: &isDir) && isDir.boolValue, sub)
        }
        for url in [dir, dir.appendingPathComponent("run")] {
            let perms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
            XCTAssertEqual(perms.int16Value & 0o777, 0o700, url.lastPathComponent)
        }
    }

    /// The real default is mlx-bar's own folder, never OptiQ Bar's.
    func testDefaultDataFolder() {
        let path = AppPaths.defaultBaseDir.path
        XCTAssertTrue(path.hasSuffix("/Library/Application Support/mlx-bar"), path)
        XCTAssertFalse(path.contains(".optiq-bar"))
    }
}

// MARK: - One mlx-bar at a time (plan §11, R10)

final class SingleInstanceLockTests: XCTestCase {
    /// Scripts/test.sh points TMPDIR into the repo; tests must honour it.
    func testTemporaryDirectoryFollowsTMPDIR() throws {
        guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"], tmp.contains(".build") else {
            throw XCTSkip("TMPDIR isn't set by Scripts/test.sh")
        }
        XCTAssertTrue(TestTemp.dir.standardizedFileURL.path.hasPrefix(URL(fileURLWithPath: tmp).standardizedFileURL.path),
                      TestTemp.dir.path)
    }

    func testSecondAcquireFailsUntilTheFirstIsReleased() throws {
        let url = TestTemp.dir.appendingPathComponent("mlxbar-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }

        var first = SingleInstanceLock.acquire(at: url)
        XCTAssertNotNil(first)
        XCTAssertNil(SingleInstanceLock.acquire(at: url), "a second copy got the lock")

        first = nil
        XCTAssertNotNil(SingleInstanceLock.acquire(at: url), "the lock wasn't released with its holder")
        _ = first
    }
}
