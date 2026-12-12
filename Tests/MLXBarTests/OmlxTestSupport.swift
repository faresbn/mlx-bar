// SPDX-License-Identifier: Apache-2.0
//
// The M5 tests' world (plan §7): a fake oMLX (Tests/fixtures/serving/
// fake-omlx.py) installed beside the fake optiq in one throwaway data folder,
// model folders in two connected sources, and a serving core with both
// engines. Nothing here loads a real model, reads ~/.omlx or touches
// mlx-bar's real data folder (plan §11, R29).

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

final class FakeOmlxWorld: @unchecked Sendable {
    /// The fake optiq's world: the data folder, supervisor, logs and run/.
    let optiq: FakeOptiqWorld
    let key = EngineKey.generate()
    /// mlx-bar's own models/ and two connected sources.
    let ownModels: URL
    let sourceA: URL
    let sourceB: URL
    let folders: Box<OmlxFolders>
    let peaksURL: URL

    var root: URL { optiq.root }
    var layout: EngineLayout { optiq.layout }
    var logs: URL { optiq.logs }
    /// oMLX's base path, and its HOME.
    var home: URL { layout.home(.omlx) }

    init() throws {
        optiq = try FakeOptiqWorld()
        let data = optiq.root.appendingPathComponent("mlx bar data", isDirectory: true)
        ownModels = data.appendingPathComponent("models", isDirectory: true)
        sourceA = optiq.root.appendingPathComponent("source A", isDirectory: true)
        sourceB = optiq.root.appendingPathComponent("source B", isDirectory: true)
        peaksURL = data.appendingPathComponent("embedding-peaks.json")
        let fm = FileManager.default
        for d in [ownModels, sourceA, sourceB, optiq.layout.home(.omlx)] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let bin = optiq.layout.folder(.omlx, "fake-0.7.3").appendingPathComponent("bin", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let exe = bin.appendingPathComponent("omlx")
        try fm.copyItem(at: ServingTestSupport.fixtures.appendingPathComponent("fake-omlx.py"), to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try optiq.layout.setCurrent(.omlx, folderName: "fake-0.7.3")
        folders = Box(OmlxFolders(modelDirs: [ownModels, sourceA], hfCache: nil))
    }

    deinit {
        for pid in enginePIDs { kill(pid, SIGKILL) }
    }

    func engine(startupLimit: Duration = .seconds(30)) -> OmlxEngine {
        OmlxEngine(supervisor: optiq.supervisor, layout: layout, key: key, logsDir: logs, startupLimit: startupLimit)
    }

    /// The fake's behaviour switches, read again on every request.
    func behave(_ options: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: options).write(to: home.appendingPathComponent("fake.json"))
    }

    // MARK: Models

    /// A model folder `dir/publisher/name`; oMLX knows it as `name`.
    func model(_ name: String? = nil, in dir: URL? = nil, publisher: String = "pub", weightGB: Double = 1,
               embedding: Bool = false, omlxID: String?? = .none) throws -> ServableModel {
        let name = name ?? "\(embedding ? "embed" : "chat")-\(UUID().uuidString.prefix(8).lowercased())"
        let folder = (dir ?? sourceA).appendingPathComponent(publisher).appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var config: [String: Any] = [
            "model_type": "qwen3", "num_hidden_layers": 4, "num_attention_heads": 8, "num_key_value_heads": 2,
            "head_dim": 64, "max_position_embeddings": FakeOptiqWorld.nativeContext,
        ]
        if embedding { config["fake_model_type"] = "embedding" }
        try JSONSerialization.data(withJSONObject: config).write(to: folder.appendingPathComponent("config.json"))
        let weights = folder.appendingPathComponent("model.safetensors")
        fm.createFile(atPath: weights.path, contents: nil)
        let handle = try FileHandle(forWritingTo: weights)
        let bytes = Int64(weightGB * 1e9)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        let facts = DiscoveredModel(
            id: "\(publisher)/\(name)", publisher: publisher, name: name, path: folder, weightsBytes: bytes,
            hasMTP: false, kvPlan: nil, moe: nil, hasVision: false, audio: .absent, template: .none,
            isOptiQ: false,
            quant: QuantProfile(scalarBits: 4, targetBPW: nil, achievedBPW: nil, highBitLayers: nil, lowBitLayers: nil, baseModel: nil),
            attention: .unknown, modelType: "qwen3", nativeContext: FakeOptiqWorld.nativeContext)
        let id: String? = switch omlxID { case .none: name; case .some(let given): given }
        return ServableModel(id: facts.id, facts: facts, sizeBytes: bytes, vision: false, canLoad: true,
                             loadBlockers: [], engine: .omlx, created: Date(timeIntervalSince1970: 1_700_000_000),
                             category: embedding ? .embedding : .chat, omlxID: id)
    }

    // MARK: Core

    struct Core {
        let core: ServingCore
        let omlx: OmlxEngine
        let optiq: OptiqEngine
        let asker: ScriptedAsker
        let spare: Box<Int64>
        let pressure: Box<MemoryPressure>
        let budget: Box<Int64>
        let models: Box<[ServableModel]>
    }

    func core(
        models: [ServableModel],
        asker: ScriptedAsker = ScriptedAsker(),
        omlx: OmlxEngine? = nil,
        budgetGB: Double = 40,
        spareGB: Double = 40,
        askBeforeLoading: Bool = true,
        apple: AppleBridge? = nil
    ) -> Core {
        let spare = Box(Int64(spareGB * 1e9))
        let pressure = Box(MemoryPressure.normal)
        let budget = Box(Int64(budgetGB * 1e9))
        let list = Box(models)
        let omlx = omlx ?? engine()
        let optiqEngine = optiq.engine()
        let folders = self.folders
        let core = ServingCore(
            optiq: optiqEngine,
            settings: ServingSettings(askBeforeLoading: askBeforeLoading, idleUnloadMinutes: 0, reserveGB: 0, overrides: [:]),
            spareFigure: .strict,
            models: { list.value },
            asker: asker,
            sample: { FakeOptiqWorld.sample(spare: spare.value, pressure: pressure.value) },
            budget: { reserveGB in
                MemoryBudget(gpuWorkingSetLimit: budget.value, physicalMemory: 64 * FakeOptiqWorld.gb,
                             reserve: Int64(reserveGB * 1e9))
            },
            apple: apple,
            omlx: omlx,
            omlxFolders: { folders.value },
            peaksURL: peaksURL)
        return Core(core: core, omlx: omlx, optiq: optiqEngine, asker: asker, spare: spare, pressure: pressure,
                    budget: budget, models: list)
    }

    // MARK: What the fake did

    var events: [String] {
        let text = (try? String(contentsOf: home.appendingPathComponent("events.log"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    /// Events of one kind ("pin", "load-start", …), for one oMLX id if given.
    func events(_ kind: String, _ id: String? = nil) -> [String] {
        events.filter { line in
            guard line.hasPrefix(kind + " ") || line == kind else { return false }
            guard let id else { return true }
            return line.split(separator: " ").dropFirst().first.map(String.init) == id
        }
    }

    /// The index of the first event that is exactly `line`, or starts with it.
    func index(_ line: String) -> Int? {
        events.firstIndex { $0 == line || $0.hasPrefix(line + " ") }
    }

    /// Each start's effective configuration, oldest first.
    var starts: [[String: Any]] {
        let text = (try? String(contentsOf: home.appendingPathComponent("starts.jsonl"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    /// The ceilings oMLX was given, in GB, oldest first.
    var ceilings: [Double] {
        events("ceiling").compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 3, parts[1] == "custom" else { return nil }
            return Double(parts[2])
        }
    }

    /// The bytes of every answer the fake finished, oldest first.
    var sent: [Data] {
        let dir = home.appendingPathComponent("sent")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".bin") }.sorted()
        return names.compactMap { try? Data(contentsOf: dir.appendingPathComponent($0)) }
    }

    /// oMLX's saved model settings.
    var savedSettings: [String: Any] {
        guard let data = FileManager.default.contents(atPath: home.appendingPathComponent("model_settings.json").path),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        return obj
    }

    /// pids of the fake oMLX (and its helper) from this world.
    var enginePIDs: [Int32] { EngineTestSupport.pids(matching: layout.root(.omlx).path + "/fake-0.7.3/bin/omlx") }

    /// Every pid either fake engine in this world is running under.
    var allEnginePIDs: [Int32] { enginePIDs + optiq.enginePIDs }

    // MARK: Requests straight to oMLX, with its key

    func direct(_ engine: OmlxEngine, _ method: String, _ path: String, json: Any? = nil,
                key: String?? = .none) async throws -> (Int, Data) {
        let baseURL = await engine.baseURL
        let base = try XCTUnwrap(baseURL)
        var req = URLRequest(url: URL(string: base.absoluteString + path)!)
        req.httpMethod = method
        if let json {
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let token: String? = switch key { case .none: self.key.value; case .some(let k): k }
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await ServingTestSupport.session.data(for: req)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

extension RunningDoor {
    struct Reply {
        let status: Int
        let body: Data
        var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
        var errorMessage: String? { (json?["error"] as? [String: Any])?["message"] as? String }
    }

    /// POST /v1/embeddings with this body.
    func embeddings(_ object: [String: Any]) async throws -> Reply {
        let body = try JSONSerialization.data(withJSONObject: object)
        let (data, response) = try await ServingTestSupport.session.data(for: request("v1/embeddings", body: body))
        return Reply(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data)
    }
}

/// Little-endian float32s from oMLX's base64 embedding.
func decodeBase64Floats(_ text: String) -> [Float]? {
    guard let data = Data(base64Encoded: text), data.count % 4 == 0 else { return nil }
    return stride(from: 0, to: data.count, by: 4).map { i in
        let bits = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24
        return Float(bitPattern: bits)
    }
}
