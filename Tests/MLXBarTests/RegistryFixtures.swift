// SPDX-License-Identifier: Apache-2.0
//
// Builds model folders for the registry tests, in a temporary folder that
// `Scripts/test.sh` keeps inside the repo. Nothing here touches a real model
// source: "Move to Trash" goes to a fixture Trash folder.

import Foundation
import MLXBarCore
import XCTest

final class RegistryFixture {
    let root: URL
    var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    var dataDir: URL { root.appendingPathComponent("data", isDirectory: true) }
    var modelsDir: URL { dataDir.appendingPathComponent("models", isDirectory: true) }
    var trash: URL { root.appendingPathComponent("Trash", isDirectory: true) }
    var outside: URL { root.appendingPathComponent("outside", isDirectory: true) }

    /// An hour ago: old enough that missing shards read as broken, not as
    /// still arriving.
    static let old = Date().addingTimeInterval(-3600)

    init(_ name: String = "registry") throws {
        root = TestTemp.dir
            .appendingPathComponent("mlxbar-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        for dir in [home, modelsDir, trash, outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Files

    @discardableResult
    func dir(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func write(_ url: URL, _ text: String) throws -> URL {
        try dir(url.deletingLastPathComponent())
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @discardableResult
    func json(_ url: URL, _ object: Any) throws -> URL {
        try dir(url.deletingLastPathComponent())
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
        return url
    }

    /// A real safetensors file: header naming `tensors` (name → bytes),
    /// then the data. `cutOff` bytes are dropped from the end, as a download
    /// cut short would. `fill` varies the contents for same-size copies.
    @discardableResult
    func safetensors(_ url: URL, _ tensors: [String: Int], cutOff: Int = 0, fill: UInt8 = 0) throws -> URL {
        try dir(url.deletingLastPathComponent())
        var header: [String: Any] = ["__metadata__": ["format": "mlx"]]
        var offset = 0
        for name in tensors.keys.sorted() {
            let n = tensors[name]!
            header[name] = ["dtype": "U8", "shape": [n], "data_offsets": [offset, offset + n]]
            offset += n
        }
        var headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        while headerData.count % 8 != 0 { headerData.append(0x20) }
        var length = UInt64(headerData.count).littleEndian
        var data = Data(bytes: &length, count: 8)
        data.append(headerData)
        data.append(Data(repeating: fill, count: max(0, offset - cutOff)))
        try data.write(to: url)
        return url
    }

    func link(_ url: URL, to target: URL) throws {
        try dir(url.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    /// Sets the modification time of everything under `url`.
    func age(_ url: URL, to date: Date = RegistryFixture.old) {
        let fm = FileManager.default
        var all = [url]
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            for case let u as URL in e { all.append(u) }
        }
        let secs = Int(date.timeIntervalSince1970)
        var times = [timeval(tv_sec: secs, tv_usec: 0), timeval(tv_sec: secs, tv_usec: 0)]
        for u in all {
            // The target (when a link resolves), then the path itself, so a
            // dangling link ages too.
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: u.path)
            _ = lutimes(u.path, &times)
        }
    }

    // MARK: Models

    static let chatConfig: [String: Any] = [
        "architectures": ["Qwen3_5ForConditionalGeneration"],
        "model_type": "qwen3_5",
        "quantization": ["bits": 4, "group_size": 64],
        "text_config": ["max_position_embeddings": 262144, "num_hidden_layers": 4],
    ]

    /// A complete model folder: config.json plus one safetensors shard.
    @discardableResult
    func model(
        _ url: URL,
        config: [String: Any] = RegistryFixture.chatConfig,
        tensors: [String: Int] = ["model.layers.0.weight": 256],
        extra: [String: String] = [:],
        fill: UInt8 = 0,
        aged: Bool = true
    ) throws -> URL {
        try json(url.appendingPathComponent("config.json"), config)
        try safetensors(url.appendingPathComponent("model.safetensors"), tensors, fill: fill)
        for (name, text) in extra { try write(url.appendingPathComponent(name), text) }
        if aged { age(url) }
        return url
    }

    /// A Hugging Face cache entry `models--org--name` in `cache`: real files
    /// in blobs/, links from snapshots/<sha>/ to them, and refs/main.
    @discardableResult
    func cacheEntry(
        _ cache: URL, repo: String, files: [String: Data], sha: String = "0123456789abcdef0123456789abcdef01234567"
    ) throws -> URL {
        let entry = cache.appendingPathComponent("models--" + repo.replacingOccurrences(of: "/", with: "--"))
        let snapshot = entry.appendingPathComponent("snapshots/\(sha)")
        try dir(entry.appendingPathComponent("blobs"))
        try dir(snapshot)
        try write(entry.appendingPathComponent("refs/main"), sha)
        for (i, (name, data)) in files.sorted(by: { $0.key < $1.key }).enumerated() {
            let blob = entry.appendingPathComponent("blobs/blob\(i)")
            try data.write(to: blob)
            let linkURL = snapshot.appendingPathComponent(name)
            try dir(linkURL.deletingLastPathComponent())
            let depth = name.split(separator: "/").count - 1
            let relative = String(repeating: "../", count: depth + 2) + "blobs/blob\(i)"
            try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: relative)
        }
        age(entry)
        return entry
    }

    func safetensorsData(_ tensors: [String: Int]) throws -> Data {
        let tmp = root.appendingPathComponent("tmp-\(UUID().uuidString).safetensors")
        try safetensors(tmp, tensors)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try Data(contentsOf: tmp)
    }

    func configData(_ config: [String: Any] = RegistryFixture.chatConfig) throws -> Data {
        try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
    }

    // MARK: Registry

    func configuration(
        watch: Bool = false,
        freeSpace: @escaping RegistryFreeSpace = { _ in Int64.max },
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> RegistryConfiguration {
        let trash = self.trash
        return RegistryConfiguration(
            dataDir: dataDir,
            modelsDir: modelsDir,
            home: home,
            environment: [:],
            watchForChanges: watch,
            missingSourceCheckInterval: .seconds(1),
            trasher: { url in
                let target = trash.appendingPathComponent("\(url.lastPathComponent)-\(UUID().uuidString.prefix(6))")
                try FileManager.default.moveItem(at: url, to: target)
                return target
            },
            freeSpace: freeSpace,
            now: now
        )
    }

    func registry(
        _ sources: [ModelSource] = [], watch: Bool = false,
        freeSpace: @escaping RegistryFreeSpace = { _ in Int64.max }
    ) async -> ModelRegistry {
        let registry = ModelRegistry(configuration: configuration(watch: watch, freeSpace: freeSpace), connectedSources: sources)
        await registry.start()
        return registry
    }
}

extension RegistrySnapshot {
    func only(_ clientID: String, file: StaticString = #filePath, line: UInt = #line) throws -> RegistryModel {
        let matches = models.filter { $0.clientID == clientID }
        XCTAssertEqual(matches.count, 1, "expected one \(clientID), got \(matches.count): \(models.map(\.clientID))", file: file, line: line)
        return try XCTUnwrap(matches.first, file: file, line: line)
    }
}
