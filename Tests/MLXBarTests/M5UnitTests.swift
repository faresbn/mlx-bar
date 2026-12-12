// SPDX-License-Identifier: Apache-2.0
//
// M5's checks that start no engine (plan §7, "Done when", the second list):
// ledger arithmetic with two engines, name collisions, the folders oMLX is
// given (R25), the embedding reservation, the pins cleared on disk, and the
// front door's embedding rules. A front door runs on a free port, but no
// engine process starts, so this runs with the unit tests.

import Foundation
import XCTest
@testable import MLXBar
@testable import MLXBarCore

final class M5UnitTests: XCTestCase {
    static let gb = FakeOptiqWorld.gb

    // MARK: Ledger arithmetic: two models in oMLX, one on optiq, Apple's model

    func testLedgerArithmeticWithTwoModelsInOmlxOneOnOptiqAndApple() {
        var ledger = Ledger()
        ledger.add(LedgerEntry(modelID: "pub/chat", engine: .omlx, reservation: 2 * Self.gb, lastUsed: Date(timeIntervalSince1970: 300)))
        ledger.add(LedgerEntry(modelID: "pub/embed", engine: .omlx, reservation: 1_500_000_000, lastUsed: Date(timeIntervalSince1970: 400)))
        ledger.add(LedgerEntry(modelID: "pub/optiq", engine: .optiq, reservation: 5 * Self.gb, lastUsed: Date(timeIntervalSince1970: 200)))
        ledger.add(LedgerEntry(modelID: ServingCore.appleID, engine: .apple, reservation: MemoryMath.appleReservation,
                               lastUsed: Date(timeIntervalSince1970: 100)))

        // oMLX is one process: its two reservations plus one overhead.
        XCTAssertEqual(ledger.counted(.omlx), 3_500_000_000 + MemoryMath.defaultEngineOverhead)
        XCTAssertEqual(ledger.counted(.optiq), 5 * Self.gb + MemoryMath.defaultEngineOverhead)
        XCTAssertEqual(ledger.counted(.apple), 2_200_000_000, "Apple's model has no engine overhead")
        XCTAssertEqual(ledger.totalCounted(), 4 * Self.gb + 5_500_000_000 + 2_200_000_000)
        // Nothing measured yet: everything is still to come, Apple's model
        // included until its first answer.
        XCTAssertEqual(ledger.stillToCome(), 4 * Self.gb + 5_500_000_000 + 2_200_000_000)

        // Each engine counts as the larger of its commitment and its footprint.
        ledger.measured[.omlx] = 4_500_000_000
        ledger.measured[.optiq] = 5_200_000_000
        XCTAssertEqual(ledger.stillToCome(), 300_000_000 + 2_200_000_000, "Apple's model hasn't answered yet")
        // After its first answer, Apple's model has allocated its reservation.
        ledger.measured[.apple] = MemoryMath.appleReservation
        XCTAssertEqual(ledger.counted(.apple), 2_200_000_000)
        XCTAssertEqual(ledger.counted(.omlx), 4_500_000_000)
        XCTAssertEqual(ledger.counted(.optiq), 5_500_000_000)
        XCTAssertEqual(ledger.totalCounted(), 4_500_000_000 + 5_500_000_000 + 2_200_000_000)
        XCTAssertEqual(ledger.stillToCome(), 300_000_000, "only optiq's unallocated 0.3 GB is still to come")

        // Weighing one oMLX model as gone ignores the measurement taken with it in.
        XCTAssertEqual(ledger.counted(.omlx, excluding: ["pub/embed"]), 2 * Self.gb + MemoryMath.defaultEngineOverhead)

        // A third oMLX model adds no second overhead: oMLX is already counted.
        let third = GateRequest(modelID: "pub/third", engine: .omlx, reservation: Self.gb)
        let fits = Gate.evaluate(third, ledger: ledger, budget: 13_500_000_000,
                                 system: SystemConditions(spareBytes: 2 * Self.gb, pressure: .normal), coldLoadInProgress: false)
        XCTAssertEqual(fits, .admit)
        // Check 1 counts oMLX at its measured 4.5 GB: 4.5 + 5.5 + 2.2 + 1
        // = 13.2 GB > 13. (Fixed 2026-11-16: the new model's own id in the
        // exclusion list no longer makes Ledger.counted ignore measurements.)
        let over = Gate.evaluate(third, ledger: ledger, budget: 13 * Self.gb,
                                 system: SystemConditions(spareBytes: 2 * Self.gb, pressure: .normal), coldLoadInProgress: false)
        // Unloading Apple's model (the least recently used) makes room.
        XCTAssertEqual(over, .overBudget(shortfall: 200_000_000, unloadable: [ServingCore.appleID]))
        XCTAssertEqual(ledger.totalCounted(excluding: ["pub/third"]), 4_500_000_000 + 5_500_000_000 + 2_200_000_000)
        // Check 2: the new model plus optiq's 0.3 GB still to come.
        let short = Gate.evaluate(third, ledger: ledger, budget: 20 * Self.gb,
                                  system: SystemConditions(spareBytes: 1_200_000_000, pressure: .normal), coldLoadInProgress: false)
        XCTAssertEqual(short, .otherApps(needed: 1_300_000_000, spare: 1_200_000_000))

        // An unload keeps oMLX's measurement while a model is left in it, and
        // drops it with the last.
        ledger.remove("pub/embed")
        XCTAssertEqual(ledger.counted(.omlx), 4_500_000_000)
        ledger.remove("pub/chat")
        XCTAssertEqual(ledger.counted(.omlx), 0)
        XCTAssertNil(ledger.measured[.omlx])
        // The first oMLX model pays oMLX's overhead again.
        let first = GateRequest(modelID: "pub/first", engine: .omlx, reservation: Self.gb)
        let verdict = Gate.evaluate(first, ledger: ledger, budget: 8 * Self.gb,
                                    system: SystemConditions(spareBytes: 20 * Self.gb, pressure: .normal), coldLoadInProgress: false)
        // 5.5 + 2.2 + 1 + 0.5 = 9.2 > 8
        XCTAssertEqual(verdict, .overBudget(shortfall: 1_200_000_000, unloadable: [ServingCore.appleID]))
    }

    // MARK: The embedding reservation

    /// Weights, plus the measured peak for a full batch (1 GB until it's
    /// measured), plus 10%; a stored peak is read back at launch.
    func testTheEmbeddingReservationUsesTheStoredPeak() async throws {
        let world = try FakeOmlxWorld()
        let e = try world.model(weightGB: 1.3, embedding: true)
        let before = await world.core(models: [e]).core.embeddingReservation(e)
        XCTAssertEqual(before, ModelMemorySpec.saturatingBytes((1.3e9 + 1e9) * 1.1))

        try JSONEncoder().encode([e.id: Int64(300_000_000)]).write(to: world.peaksURL)
        let c = world.core(models: [e])
        let after = await c.core.embeddingReservation(e)
        XCTAssertEqual(after, ModelMemorySpec.saturatingBytes((1.3e9 + 3e8) * 1.1))
        let listed = await c.core.catalog(includeEmbeddings: true)
        XCTAssertEqual(listed.map(\.reservation), [after])
        XCTAssertEqual(listed.map(\.category), [.embedding])
    }

    // MARK: Pins on disk

    func testClearPinsClearsEveryPinAndKeepsTheRest() throws {
        let dir = try EngineTestSupport.tempDir("pins")
        let url = dir.appendingPathComponent("model_settings.json")
        try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "models": ["a": ["is_pinned": true, "max_context_window": 4096], "b": ["is_pinned": false]],
            "nested": [["is_pinned": true, "other": "x"]],
        ]).write(to: url)
        try OmlxEngine.clearPins(base: dir)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let models = try XCTUnwrap(obj["models"] as? [String: [String: Any]])
        XCTAssertEqual(models["a"]?["is_pinned"] as? Bool, false)
        XCTAssertEqual(models["a"]?["max_context_window"] as? Int, 4096)
        XCTAssertEqual(models["b"]?["is_pinned"] as? Bool, false)
        XCTAssertEqual((obj["nested"] as? [[String: Any]])?.first?["is_pinned"] as? Bool, false)
        XCTAssertEqual((obj["nested"] as? [[String: Any]])?.first?["other"] as? String, "x")
        XCTAssertEqual(obj["version"] as? Int, 1)
        // No file, nothing written.
        let empty = try EngineTestSupport.tempDir("pins")
        try OmlxEngine.clearPins(base: empty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.appendingPathComponent("model_settings.json").path))

        // Fails closed: unreadable settings throw, and are left as they were.
        let bad = try EngineTestSupport.tempDir("pins")
        let badURL = bad.appendingPathComponent("model_settings.json")
        for contents in ["{\"models\": {\"a\": {\"is_pinned\": tr", "[1, 2]"] {
            try Data(contents.utf8).write(to: badURL)
            XCTAssertThrowsError(try OmlxEngine.clearPins(base: bad), contents)
            XCTAssertEqual(try String(contentsOf: badURL, encoding: .utf8), contents)
        }
    }

    /// oMLX's settings file: the ceiling in GiB, never a key, distributed
    /// inference off, everything else kept.
    func testWriteSettingsSetsTheCeilingInGiBAndNoKey() throws {
        let dir = try EngineTestSupport.tempDir("settings")
        let url = dir.appendingPathComponent("settings.json")
        try OmlxEngine.writeSettings(base: dir, ceilingBytes: 3 * 1_073_741_824 / 2)
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((saved["memory"] as? [String: Any])?["memory_guard_custom_ceiling_gb"] as? Double, 1.5)
        XCTAssertEqual((saved["memory"] as? [String: Any])?["memory_guard_tier"] as? String, "custom")
        XCTAssertTrue((saved["auth"] as? [String: Any])?["api_key"] is NSNull)

        try JSONSerialization.data(withJSONObject: ["auth": ["api_key": "secret", "other": 2], "models": ["x": 1]]).write(to: url)
        try OmlxEngine.writeSettings(base: dir, ceilingBytes: 0)
        saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertTrue((saved["auth"] as? [String: Any])?["api_key"] is NSNull)
        XCTAssertEqual((saved["auth"] as? [String: Any])?["other"] as? Int, 2)
        XCTAssertEqual((saved["models"] as? [String: Any])?["x"] as? Int, 1)
        XCTAssertEqual((saved["memory"] as? [String: Any])?["memory_guard_custom_ceiling_gb"] as? Double, 0.5, "floored")
        XCTAssertEqual((saved["server"] as? [String: Any])?["distributed_inference_enabled"] as? Bool, false)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("secret"))
    }

    // MARK: Apple's reservation (check 2)

    /// Apple's 2.2 GB counts as still to come until its first answer, and
    /// as allocated after it.
    func testApplesReservationIsStillToComeUntilItsFirstAnswer() async throws {
        let world = try FakeOmlxWorld()
        let stub = StubAppleBackend()
        let core = world.core(models: [], apple: AppleBridge(makeBackend: { stub })).core
        let token = try await core.acquireApple()
        var ledger = await core.ledger
        XCTAssertEqual(ledger.stillToCome(), MemoryMath.appleReservation)
        XCTAssertNil(ledger.measured[.apple])
        await core.releaseApple(token)
        ledger = await core.ledger
        XCTAssertEqual(ledger.measured[.apple], MemoryMath.appleReservation)
        XCTAssertEqual(ledger.stillToCome(), 0)
        XCTAssertEqual(ledger.counted(.apple), MemoryMath.appleReservation)
    }

    // MARK: Error types

    func testRefusalsHaveOpenAIsErrorTypes() {
        XCTAssertEqual(FrontDoor.errorType(.tooBig(model: "m", needed: 2, budget: 1)), "invalid_request_error")
        XCTAssertEqual(FrontDoor.errorType(.notLoadable(model: "m", why: "x")), "invalid_request_error")
        XCTAssertEqual(FrontDoor.errorType(.unknownModel("m")), "not_found_error")
        XCTAssertEqual(FrontDoor.errorType(.declined("x")), "server_error")
        XCTAssertEqual(FrontDoor.errorType(.engineFailed("x")), "server_error")
        XCTAssertTrue(FrontDoor.isErrorEnvelope(Data(#"{"error": {"message": "oom"}}"#.utf8)))
        XCTAssertFalse(FrontDoor.isErrorEnvelope(Data(#"{"object": "list", "data": []}"#.utf8)))
        XCTAssertFalse(FrontDoor.isErrorEnvelope(Data(#"{"error": null, "data": [1]}"#.utf8)))
        XCTAssertFalse(FrontDoor.isErrorEnvelope(Data("not json".utf8)))
    }

    // MARK: R25: the folders oMLX is given

    func testTheHuggingFaceCacheGoesThroughOmlxsSwitchNeverItsFolders() {
        var config = AppConfig.default
        config.modelSources = [
            ModelSource(path: "/Volumes/Models/mine", kind: .folder),
            ModelSource(path: "/Users/x/.lmstudio/models", kind: .lmStudio),
            ModelSource(path: "/Users/x/.cache/huggingface/hub", kind: .huggingFaceCache),
        ]
        let with = AppServices.omlxFolders(for: config)
        XCTAssertEqual(with.modelDirs.map(\.path), [AppPaths.modelsDir.path, "/Volumes/Models/mine", "/Users/x/.lmstudio/models"])
        XCTAssertEqual(with.hfCache?.path, "/Users/x/.cache/huggingface/hub")
        XCTAssertFalse(with.modelDirs.contains { $0.path.contains("huggingface") })

        config.modelSources.removeLast()
        let without = AppServices.omlxFolders(for: config)
        XCTAssertNil(without.hfCache)
        XCTAssertEqual(without.modelDirs.first, AppPaths.modelsDir, "mlx-bar's own models/ is always there")

        config.modelSources = []
        XCTAssertEqual(AppServices.omlxFolders(for: config).modelDirs, [AppPaths.modelsDir], "the list is never empty")
    }

    // MARK: Collision detection

    /// oMLX knows a model by its folder name. A name held by two folders,
    /// in any source and ignoring case, runs in place for neither; a blocked
    /// model (code, R3) counts too. The same files reached twice are one
    /// model, not a collision. A collided model gets the "copy" error.
    func testFolderNameCollisionsCantRunOnOmlxInPlace() async throws {
        let fx = try RegistryFixture("collisions")
        defer { fx.cleanUp() }
        let a = fx.root.appendingPathComponent("a"), b = fx.root.appendingPathComponent("b")
        let c = fx.root.appendingPathComponent("c")
        try fx.model(a.appendingPathComponent("pub1/same-name"), fill: 1)
        try fx.model(b.appendingPathComponent("pub2/same-name"), fill: 2)
        try fx.model(a.appendingPathComponent("pub3/unique"), fill: 3)
        try fx.model(a.appendingPathComponent("pub4/Case-Name"), fill: 4)
        try fx.model(b.appendingPathComponent("pub5/case-name"), fill: 5)
        try fx.model(a.appendingPathComponent("pub7/shadowed"), fill: 7)
        var withCode = RegistryFixture.chatConfig
        withCode["auto_map"] = ["AutoModelForCausalLM": "modeling.Model"]
        try fx.model(b.appendingPathComponent("pub6/shadowed"), config: withCode, fill: 6)
        // The same folder reached through a link in another source.
        let aliased = try fx.model(a.appendingPathComponent("pub8/aliased"), fill: 8)
        try fx.link(c.appendingPathComponent("pub8/aliased"), to: aliased)

        let registry = await fx.registry([
            ModelSource(path: a.path, kind: .folder), ModelSource(path: b.path, kind: .folder),
            ModelSource(path: c.path, kind: .folder),
        ])
        await registry.setServingEngines([.optiq, .omlx])
        let snapshot = await registry.snapshot
        XCTAssertFalse(snapshot.listable.contains { $0.clientID == "pub6/shadowed" }, "the model with code should be blocked")

        let servable = await AppServices.servable(registry)
        let byID = Dictionary(servable.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(byID["pub3/unique"]?.omlxID, "unique")
        XCTAssertEqual(byID["pub3/unique"]?.engine, .omlx, "plain MLX chat runs on oMLX")
        XCTAssertEqual(byID["pub8/aliased"]?.omlxID, "aliased", "one model reached twice isn't a collision")
        for id in ["pub1/same-name", "pub2/same-name", "pub4/Case-Name", "pub5/case-name", "pub7/shadowed"] {
            XCTAssertNotNil(byID[id], "\(id) should be servable: \(byID.keys.sorted())")
            XCTAssertNil(byID[id]?.omlxID, "\(id) shares its folder name, so it can't run on oMLX in place")
        }

        // Through the core: refused before anything starts, with the way out.
        let world = try FakeOmlxWorld()
        let core = world.core(models: servable).core
        do {
            _ = try await core.acquire(modelID: "pub2/same-name")
            XCTFail("a collided model was served")
        } catch let error as ServingError {
            guard case .notLoadable = error else { return XCTFail("\(error)") }
            XCTAssertEqual(error.httpStatus, 400)
            XCTAssertTrue(error.description.contains("same folder name"), error.description)
            XCTAssertTrue(error.description.contains("Copy it into mlx-bar"), error.description)
        }
        let listed = await core.catalog().map(\.id)
        XCTAssertTrue(listed.contains("pub3/unique"))
        XCTAssertFalse(listed.contains("pub2/same-name"), "a model that can't run isn't listed")
        XCTAssertTrue(world.enginePIDs.isEmpty)
    }

    // MARK: The front door's embedding rules

    private func door(_ models: [ServableModel], world: FakeOmlxWorld) async throws -> (RunningDoor, ServingCore) {
        let core = world.core(models: models).core
        return (try await RunningDoor.start(core, logsDir: world.logs), core)
    }

    /// Up to 500 inputs per request; a missing, empty or malformed input is
    /// 400, all before the gate, so nothing starts.
    func testEmbeddingRequestsAreCheckedBeforeTheGate() async throws {
        let world = try FakeOmlxWorld()
        let e = try world.model(embedding: true)
        let (door, _) = try await door([e], world: world)
        defer { Task { await door.stop() } }

        let tooMany = try await door.embeddings(["model": e.id, "input": Array(repeating: "chunk", count: 501)])
        XCTAssertEqual(tooMany.status, 400)
        XCTAssertTrue(tooMany.errorMessage?.contains("between 1 and 500") ?? false, "\(String(describing: tooMany.errorMessage))")
        let missing = try await door.embeddings(["model": e.id])
        XCTAssertEqual(missing.status, 400)
        XCTAssertTrue(missing.errorMessage?.contains("no input") ?? false)
        let empty = try await door.embeddings(["model": e.id, "input": [String]()])
        XCTAssertEqual(empty.status, 400)
        let wrongShape = try await door.embeddings(["model": e.id, "input": ["a": 1]])
        XCTAssertEqual(wrongShape.status, 400)
        let noModel = try await door.embeddings(["input": "hello"])
        XCTAssertEqual(noModel.status, 400)
        XCTAssertTrue(noModel.errorMessage?.contains("no model") ?? false)
        let unknown = try await door.embeddings(["model": "nobody/nothing", "input": "hello"])
        XCTAssertEqual(unknown.status, 404)
        XCTAssertEqual((unknown.json?["error"] as? [String: Any])?["type"] as? String, "not_found_error")
        XCTAssertTrue(world.starts.isEmpty, "oMLX started for a refused request")
        await door.stop()
    }

    /// An embeddings request naming a chat model, on oMLX or optiq, is
    /// refused before the gate: nothing loads or swaps.
    func testEmbeddingsForAChatModelLoadNothing() async throws {
        let world = try FakeOmlxWorld()
        let chat = try world.model(), optiqModel = try world.optiq.model()
        let (door, core) = try await door([chat, optiqModel], world: world)
        for m in [chat, optiqModel] {
            let reply = try await door.embeddings(["model": m.id, "input": "hello"])
            XCTAssertEqual(reply.status, 400, m.id)
            XCTAssertTrue(reply.errorMessage?.contains("isn't an embedding model") ?? false, "\(String(describing: reply.errorMessage))")
            XCTAssertEqual((reply.json?["error"] as? [String: Any])?["type"] as? String, "invalid_request_error")
        }
        XCTAssertTrue(world.starts.isEmpty, "oMLX started")
        XCTAssertTrue(world.optiq.events("start").isEmpty, "optiq started")
        let resident = await core.snapshot.resident
        XCTAssertTrue(resident.isEmpty)
        await door.stop()
    }

    /// Embedding models aren't in /v1/models unless "List embedding models
    /// to clients" is on; /v1/models/status always lists them, marked
    /// "embedding".
    func testEmbeddingModelsAreListedOnlyWithTheSetting() async throws {
        let world = try FakeOmlxWorld()
        let e = try world.model(embedding: true)
        let chat = try world.model()
        let (door, core) = try await door([e, chat], world: world)

        func ids() async throws -> [String] {
            let (status, json) = try await door.get("v1/models")
            XCTAssertEqual(status, 200)
            return ((json as? [String: Any])?["data"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        }
        let byDefault = try await ids()
        XCTAssertEqual(byDefault, [chat.id])

        var settings = ServingSettings(askBeforeLoading: true, idleUnloadMinutes: 0, reserveGB: 0, overrides: [:])
        settings.listEmbeddingModels = true
        await core.update(settings: settings)
        let withSetting = try await ids()
        XCTAssertEqual(withSetting, [chat.id, e.id].sorted())

        settings.listEmbeddingModels = false
        await core.update(settings: settings)
        let (status, json) = try await door.get("v1/models/status")
        XCTAssertEqual(status, 200)
        let models = ((json as? [String: Any])?["models"] as? [[String: Any]]) ?? []
        let types = Dictionary(models.compactMap { m in (m["id"] as? String).map { ($0, m["model_type"] as? String ?? "") } },
                               uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(types[e.id], "embedding")
        XCTAssertEqual(types[chat.id], "llm")
        XCTAssertTrue(world.starts.isEmpty)
        await door.stop()
    }

    // MARK: Consultation 7 (plan §7.5)

    /// 9 (R15): keep-alive bytes don't count as an engine making progress;
    /// anything with an answer in it does.
    func testKeepAlivesDontCountAsProgress() {
        XCTAssertTrue(UpstreamCall.isKeepAlive(Data(" ".utf8), eventStream: false))
        XCTAssertTrue(UpstreamCall.isKeepAlive(Data("  \n ".utf8), eventStream: false))
        XCTAssertTrue(UpstreamCall.isKeepAlive(Data(": keep-alive\n\n".utf8), eventStream: true))
        XCTAssertFalse(UpstreamCall.isKeepAlive(Data(": 1}".utf8), eventStream: false), "a JSON body split at a colon")
        XCTAssertFalse(UpstreamCall.isKeepAlive(Data("data: {}\n\n".utf8), eventStream: true))
        XCTAssertFalse(UpstreamCall.isKeepAlive(Data(": keep-alive\n\ndata: {}\n\n".utf8), eventStream: true))
        XCTAssertFalse(UpstreamCall.isKeepAlive(Data(" {\"id\":1}".utf8), eventStream: false))

        // A keep-alive split across chunks is still one (peer re-check).
        var lines = UpstreamCall.KeepAliveLines()
        XCTAssertFalse(lines.carriesAnswer(Data(":".utf8), eventStream: true))
        XCTAssertFalse(lines.carriesAnswer(Data(" keep-alive\n\n".utf8), eventStream: true))
        XCTAssertFalse(lines.carriesAnswer(Data(": keep".utf8), eventStream: true))
        XCTAssertFalse(lines.carriesAnswer(Data("-alive\n\n".utf8), eventStream: true))
        XCTAssertTrue(lines.carriesAnswer(Data("da".utf8), eventStream: true))
        XCTAssertTrue(lines.carriesAnswer(Data("ta: {}\n\n".utf8), eventStream: true), "the rest of a data line is answer")
    }

    /// 3 (R3): before the registry's first rescan after launch, nothing is
    /// served from last run's cache.
    func testNothingIsServedBeforeTheFirstRescan() async throws {
        let fx = try RegistryFixture("first-scan")
        let a = fx.root.appendingPathComponent("a")
        try fx.model(a.appendingPathComponent("pub/one"), fill: 1)
        let registry = ModelRegistry(configuration: fx.configuration(watch: false, freeSpace: { _ in Int64.max }),
                                     connectedSources: [ModelSource(path: a.path, kind: .folder)])
        await registry.setServingEngines([.optiq])
        let before = await AppServices.servable(registry)
        XCTAssertTrue(before.isEmpty, "\(before.map(\.id))")
        await registry.start()
        let after = await AppServices.servable(registry)
        XCTAssertEqual(after.map(\.id), ["pub/one"])
    }

    /// 7: optiq's side-car weights in `optiq/` count; 6: with the quantized
    /// cache switched off, the 16-bit cache is what's reserved.
    func testSideCarsCountAndASwitchedOffKVConfigReservesTheFullCache() throws {
        let fixture = MemoryLedgerTests.fixtures.appendingPathComponent("mlx-community--Qwen3.5-4B-OptiQ-4bit")
        let dir = try EngineTestSupport.tempDir("spec")
        for name in ["config.json", "kv_config.json"] {
            try FileManager.default.copyItem(at: fixture.appendingPathComponent(name), to: dir.appendingPathComponent(name))
        }
        try Data(count: 1_000).write(to: dir.appendingPathComponent("model.safetensors"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("optiq"), withIntermediateDirectories: true)
        try Data(count: 400).write(to: dir.appendingPathComponent("optiq/mtp.safetensors"))
        try Data(count: 50).write(to: dir.appendingPathComponent("optiq/notes.txt"))

        let on = try ModelMemorySpec.read(modelDirectory: dir)
        XCTAssertEqual(on.weightBytes, 1_400, "the side-car wasn't counted")
        let off = try ModelMemorySpec.read(modelDirectory: dir, useKVConfig: false)
        XCTAssertEqual(off.weightBytes, 1_400)
        XCTAssertGreaterThan(MemoryMath.reservation(off, context: 8_192), MemoryMath.reservation(on, context: 8_192),
                             "a 16-bit cache must reserve more than the quantized one")
    }

    /// 16 (R22): exact names win; a case-insensitive match is used only when
    /// it's the only one.
    func testAnAmbiguousCaseInsensitiveNameIsRefused() throws {
        let world = try FakeOmlxWorld()
        let upper = try world.model("X", publisher: "Qwen"), lower = try world.model("x", in: world.sourceB, publisher: "qwen")
        let all = [upper, lower]
        XCTAssertEqual(ServingCore.pick("Qwen/X", from: all)?.facts.path, upper.facts.path)
        XCTAssertEqual(ServingCore.pick("qwen/x", from: all)?.facts.path, lower.facts.path)
        XCTAssertNil(ServingCore.pick("QWEN/X", from: all), "an ambiguous name picked a model")
        XCTAssertEqual(ServingCore.pick("QWEN/X", from: [upper])?.facts.path, upper.facts.path)
    }

    /// 15: a plain chat model in a Hugging Face cache, which oMLX can't run
    /// in place, stays on optiq once oMLX is installed.
    func testACacheModelStaysOnOptiqWhenOmlxIsInstalled() async throws {
        let fx = try RegistryFixture("cache-engine")
        let cache = fx.root.appendingPathComponent("hub")
        try fx.cacheEntry(cache, repo: "pub/cached", files: [
            "config.json": try fx.configData(),
            "model.safetensors": try fx.safetensorsData(["w": 1_000]),
        ])
        let registry = await fx.registry([ModelSource(path: cache.path, kind: .huggingFaceCache)])
        await registry.setServingEngines([.optiq, .omlx])
        let servable = await AppServices.servable(registry)
        let m = try XCTUnwrap(servable.first { $0.id == "pub/cached" }, "\(servable.map(\.id))")
        XCTAssertEqual(m.engine, .optiq)
        XCTAssertNil(m.omlxID)
    }
}
