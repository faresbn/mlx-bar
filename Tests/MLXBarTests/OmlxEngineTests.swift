// SPDX-License-Identifier: Apache-2.0
//
// oMLX under mlx-bar (plan §7, M5), against the fake oMLX: configured by the
// environment only and confined to mlx-bar's folder, the key (R2), the
// Hugging Face cache through oMLX's own switch (R25), pins cleared while
// it's stopped, the start-up wait (R14), and its admin calls read back.
// Starts processes, so it runs as its own class in Scripts/test.sh.

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class OmlxEngineTests: XCTestCase {
    var world: FakeOmlxWorld!
    var engines: [OmlxEngine] = []

    override func setUpWithError() throws {
        world = try FakeOmlxWorld()
    }

    override func tearDown() async throws {
        for e in engines { await e.stop() }
        let gone = await ServingTestSupport.waitFor(15) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone, "a fake oMLX outlived its test")
    }

    private func engine(startupLimit: Duration = .seconds(30)) -> OmlxEngine {
        let e = world.engine(startupLimit: startupLimit)
        engines.append(e)
        return e
    }

    /// Everything through the environment, `serve` alone on the command
    /// line; its base path and HOME are its own folder, so its cluster script
    /// lands there, not in ~/.omlx; the Hugging Face cache is off; the SSD
    /// cache is capped. R2: the key is in no command line, run record or log,
    /// and a missing or wrong key gets 401, admin routes included.
    func testConfiguredByEnvironmentAndConfinedToItsFolder() async throws {
        let m = try world.model()
        let omlx = engine()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)

        let start = try XCTUnwrap(world.starts.last)
        XCTAssertEqual(start["argv"] as? [String], ["serve"])
        XCTAssertEqual(start["host"] as? String, "127.0.0.1")
        XCTAssertEqual(start["model_dirs"] as? [String], [world.ownModels.path, world.sourceA.path])
        XCTAssertEqual(start["hf_cache_enabled"] as? String, "false")
        XCTAssertTrue(start["hf_cache"] is NSNull, "\(String(describing: start["hf_cache"]))")
        XCTAssertTrue(start["hf_hub_cache_env"] is NSNull)
        XCTAssertEqual(start["ssd_cache_max_size"] as? String, "4GB")
        XCTAssertEqual(start["base_path"] as? String, world.home.path)
        XCTAssertEqual(start["home"] as? String, world.home.path)
        XCTAssertEqual(start["key_set"] as? Bool, true)
        XCTAssertEqual(start["models"] as? [String], [m.omlxID!])
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.home.appendingPathComponent(".omlx/bin/x").path),
                      "oMLX's cluster script should land in its own HOME, inside mlx-bar's folder")

        // The key.
        let ok = try await world.direct(omlx, "GET", "/v1/models/status")
        XCTAssertEqual(ok.0, 200)
        for key: String? in [nil, "not-the-key"] {
            let status = try await world.direct(omlx, "GET", "/v1/models/status", key: .some(key))
            XCTAssertEqual(status.0, 401, "status with key \(String(describing: key))")
            let admin = try await world.direct(omlx, "POST", "/admin/api/global-settings",
                                               json: ["memory_guard_tier": "custom"], key: .some(key))
            XCTAssertEqual(admin.0, 401, "admin with key \(String(describing: key))")
        }
        let health = try await world.direct(omlx, "GET", "/health", key: .some(nil))
        XCTAssertEqual(health.0, 200)

        let record = try XCTUnwrap(SupervisorRecordStore.all(runDir: world.optiq.runDir).first)
        let child = try XCTUnwrap(record.child)
        let argv = ServingTestSupport.commandLine(of: child.pid)
        XCTAssertTrue(argv.hasSuffix("bin/omlx serve"), "not oMLX's command line: \(argv)")
        XCTAssertFalse(argv.contains(world.key.value))
        XCTAssertTrue(EngineTestSupport.pids(matching: world.key.value).isEmpty, "the key is in some process's arguments")
        for name in try FileManager.default.contentsOfDirectory(atPath: world.optiq.runDir.path) {
            let text = try String(contentsOf: world.optiq.runDir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(text.contains(world.key.value), name)
        }

        await omlx.stop()
        let running = await omlx.isRunning
        XCTAssertFalse(running)
        XCTAssertTrue(world.optiq.logText.contains("fake omlx serving"), "oMLX's output should be logged")
        XCTAssertFalse(world.optiq.logText.contains(world.key.value), "the key is in a log")
        XCTAssertFalse(try String(contentsOf: world.home.appendingPathComponent("starts.jsonl"), encoding: .utf8)
            .contains(world.key.value))
        let gone = await ServingTestSupport.waitFor(10) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone)
        XCTAssertTrue(SupervisorRecordStore.all(runDir: world.optiq.runDir).isEmpty)
    }

    /// R25: a connected cache goes through oMLX's own switch and
    /// HF_HUB_CACHE, never OMLX_MODEL_DIR; oMLX's effective folders then
    /// match, and the core's folder check passes.
    func testAConnectedCacheGoesThroughOmlxsOwnSwitch() async throws {
        let cache = world.root.appendingPathComponent("hf cache", isDirectory: true)
        let snapshot = cache.appendingPathComponent("models--org--cached/snapshots/0123abcd", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        let m = try world.model()
        world.folders.value = OmlxFolders(modelDirs: [world.ownModels, world.sourceA], hfCache: cache)

        let c = world.core(models: [m], omlx: engine())
        try await c.omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
        let start = try XCTUnwrap(world.starts.last)
        XCTAssertEqual(start["hf_cache_enabled"] as? String, "true")
        XCTAssertEqual(start["hf_hub_cache_env"] as? String, cache.path)
        XCTAssertEqual(start["hf_cache"] as? String, cache.path)
        XCTAssertEqual(start["model_dirs"] as? [String], [world.ownModels.path, world.sourceA.path],
                       "the cache must never be an ordinary folder")
        let status = try await c.omlx.status()
        XCTAssertEqual(Set(status.map(\.id)), [m.omlxID!, "cached"])
        XCTAssertEqual(status.first { $0.id == "cached" }?.sourcePath, snapshot.path)
        try await c.core.checkFolders(c.omlx)
        let running = await c.omlx.isRunning
        XCTAssertTrue(running, "matching folders must not stop oMLX")
        await c.core.stopEverything()
    }

    /// Pins left in oMLX's saved settings (a crash, or oMLX's own app) are
    /// cleared while it's stopped, so nothing reloads by itself at start.
    func testPinsOnDiskAreClearedBeforeItStarts() async throws {
        let a = try world.model(), b = try world.model()
        try JSONSerialization.data(withJSONObject: [
            "models": [a.omlxID!: ["is_pinned": true, "max_context_window": 4096], b.omlxID!: ["is_pinned": true]],
        ]).write(to: world.home.appendingPathComponent("model_settings.json"))

        let omlx = engine()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
        XCTAssertEqual(world.starts.last?["pinned_at_start"] as? [String], [])
        XCTAssertTrue(world.events("preload").isEmpty, "a pinned model reloaded by itself: \(world.events)")
        let status = try await omlx.status()
        XCTAssertTrue(status.allSatisfy { !$0.pinned && !$0.loaded }, "\(status)")
        XCTAssertEqual(status.first { $0.id == a.omlxID }?.maxContextWindow, 4096, "other settings are kept")
    }

    /// The ceiling reaches oMLX through its settings file, written before it
    /// starts, in GiB (oMLX multiplies by 1024³), with no API key in it, and
    /// distributed inference off; settings oMLX keeps are left alone. A start
    /// doesn't use the admin API, which would save the key into that file (R2).
    func testTheCeilingGoesIntoItsSettingsFileWithoutTheKey() async throws {
        _ = try world.model()
        let url = world.home.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: [
            "auth": ["api_key": "a-key-left-by-omlx", "skip_api_key_verification": true],
            "memory": ["memory_guard_tier": "balanced", "other": 1],
            "ui": ["theme": "dark"],
        ]).write(to: url)
        let omlx = engine()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 20 * 1_073_741_824)

        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let auth = try XCTUnwrap(saved["auth"] as? [String: Any])
        XCTAssertTrue(auth["api_key"] is NSNull, "\(String(describing: auth["api_key"]))")
        XCTAssertEqual(auth["skip_api_key_verification"] as? Bool, false)
        let memory = try XCTUnwrap(saved["memory"] as? [String: Any])
        XCTAssertEqual(memory["memory_guard_tier"] as? String, "custom")
        XCTAssertEqual(try XCTUnwrap(memory["memory_guard_custom_ceiling_gb"] as? Double), 20, accuracy: 1e-9)
        XCTAssertEqual(memory["other"] as? Int, 1)
        XCTAssertEqual((saved["ui"] as? [String: Any])?["theme"] as? String, "dark")
        XCTAssertEqual((saved["server"] as? [String: Any])?["distributed_inference_enabled"] as? Bool, false)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(world.key.value))

        // What oMLX read at start.
        let start = try XCTUnwrap(world.starts.last)
        XCTAssertEqual(start["memory_guard_tier"] as? String, "custom")
        XCTAssertEqual(try XCTUnwrap(start["ceiling_gb"] as? Double), 20, accuracy: 1e-9)
        XCTAssertTrue(start["settings_api_key"] is NSNull)
        XCTAssertEqual(start["distributed"] as? Bool, false)
        let dirs = try await omlx.effectiveModelDirs()
        XCTAssertEqual(dirs, [world.ownModels.path, world.sourceA.path])
        XCTAssertTrue(world.events("global-settings-post").isEmpty, "mlx-bar called the admin API that saves the key")

        // A tiny ceiling is floored at 0.5 GiB.
        await omlx.stop()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 1_000)
        XCTAssertEqual(try XCTUnwrap(world.starts.last?["ceiling_gb"] as? Double), 0.5, accuracy: 1e-9)
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains(world.key.value))
        XCTAssertTrue(world.events("global-settings-post").isEmpty)
    }

    /// A live ceiling change reaches the running oMLX through its admin API,
    /// which saves the key into its settings file; mlx-bar clears it straight
    /// after. The same half-GiB step calls nothing, and a stopped oMLX is
    /// left alone.
    func testALiveCeilingChangeLeavesNoKeyOnDisk() async throws {
        _ = try world.model()
        let omlx = engine()
        let gib: Int64 = 1_073_741_824
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 20 * gib)
        var held = await omlx.heldCeilingGiB
        XCTAssertEqual(held, 20)

        try await omlx.setCeiling(bytes: 12 * gib + gib / 3)   // 12.33 GiB, held as 12
        XCTAssertEqual(world.events("global-settings-post").count, 1)
        XCTAssertEqual(world.ceilings.last ?? 0, 12, accuracy: 1e-9, "\(world.ceilings)")
        held = await omlx.heldCeilingGiB
        XCTAssertEqual(held, 12)
        let url = world.home.appendingPathComponent("settings.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains(world.key.value), "the key stayed on disk")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual((saved["memory"] as? [String: Any])?["memory_guard_custom_ceiling_gb"] as? Double, 12)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)

        try await omlx.setCeiling(bytes: 12 * gib + gib / 4)   // same step
        XCTAssertEqual(world.events("global-settings-post").count, 1, "the same step called oMLX again")

        await omlx.stop()
        held = await omlx.heldCeilingGiB
        XCTAssertNil(held)
        try await omlx.setCeiling(bytes: 5 * gib)
        XCTAssertEqual(world.events("global-settings-post").count, 1, "a stopped oMLX was called")
    }

    /// Clearing the pins fails closed: model settings that can't be read
    /// stop the start, and the file is left as it was.
    func testUnreadableModelSettingsStopTheStart() async throws {
        _ = try world.model()
        let url = world.home.appendingPathComponent("model_settings.json")
        let corrupt = Data("{\"models\": {\"x\": {\"is_pinned\": true".utf8)
        try corrupt.write(to: url)
        let omlx = engine()
        do {
            try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
            XCTFail("oMLX started with pins that couldn't be cleared")
        } catch let error as OmlxEngineError {
            guard case .failedToStart(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("pins"), why)
        }
        XCTAssertTrue(world.starts.isEmpty, "oMLX ran")
        let running = await omlx.isRunning
        XCTAssertFalse(running)
        XCTAssertEqual(try Data(contentsOf: url), corrupt, "the unreadable file was changed")
    }

    /// R14: an oMLX that never becomes healthy is stopped on time, with its
    /// last lines.
    func testANeverHealthyOmlxIsStoppedOnTime() async throws {
        try world.behave(["never_healthy": true])
        let omlx = engine(startupLimit: .seconds(2))
        let begin = ContinuousClock.now
        do {
            try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
            XCTFail("a never-healthy oMLX was accepted")
        } catch let error as OmlxEngineError {
            guard case .neverHealthy(let seconds, let lines) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(seconds, 2)
            XCTAssertTrue(lines.contains("fake omlx serving"), "the last lines are shown: \(lines)")
        }
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(15))
        let gone = await ServingTestSupport.waitFor(10) { self.world.enginePIDs.isEmpty }
        XCTAssertTrue(gone, "the never-healthy oMLX was left running")
        let running = await omlx.isRunning
        XCTAssertFalse(running)
    }

    /// An unload answered 409 (still loading) waits for the load to end,
    /// then unloads; it returns only when the status shows the model gone.
    func testAnUnloadAnswered409WaitsForTheLoadToEnd() async throws {
        let m = try world.model()
        let id = try XCTUnwrap(m.omlxID)
        try world.behave(["load_delay": 2.5, "unload_delay": 0.5])
        let omlx = engine()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
        let loading = Task { try await omlx.load(id) }
        let started = await ServingTestSupport.waitFor(10) { !self.world.events("load-start", id).isEmpty }
        XCTAssertTrue(started)
        try await omlx.unload(id)
        try await loading.value

        XCTAssertFalse(world.events("unload-409", id).isEmpty, "the unload wasn't answered 409: \(world.events)")
        let loaded = try XCTUnwrap(world.index("loaded \(id)"))
        let unload = try XCTUnwrap(world.index("unload \(id)"))
        let unloaded = try XCTUnwrap(world.index("unloaded \(id)"), "unload returned before oMLX showed the model gone")
        XCTAssertLessThan(loaded, unload)
        XCTAssertLessThan(unload, unloaded)
        let status = try await omlx.status()
        XCTAssertEqual(status.first { $0.id == id }?.loaded, false)
    }

    /// A pin and a context cap are confirmed from the status; one that
    /// doesn't take is an error.
    func testPinsAndContextCapsAreReadBack() async throws {
        let m = try world.model()
        let id = try XCTUnwrap(m.omlxID)
        let omlx = engine()
        try await omlx.ensureRunning(world.folders.value, ceilingBytes: 10_000_000_000)
        try await omlx.pin(id, true)
        try await omlx.setContextCap(id, 6144)
        var status = try await omlx.status().first { $0.id == id }
        XCTAssertEqual(status?.pinned, true)
        XCTAssertEqual(status?.maxContextWindow, 6144)
        try await omlx.pin(id, false)
        status = try await omlx.status().first { $0.id == id }
        XCTAssertEqual(status?.pinned, false)

        try world.behave(["ignore_pin": true, "ignore_ctx": true])
        do {
            try await omlx.pin(id, true)
            XCTFail("a pin that didn't take was accepted")
        } catch let error as OmlxEngineError {
            XCTAssertTrue(error.description.contains("didn't take"), error.description)
        }
        do {
            try await omlx.setContextCap(id, 4096)
            XCTFail("a context cap that didn't take was accepted")
        } catch let error as OmlxEngineError {
            XCTAssertTrue(error.description.contains("didn't take"), error.description)
        }
    }
}
