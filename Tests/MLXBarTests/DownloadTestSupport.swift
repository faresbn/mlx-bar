// SPDX-License-Identifier: Apache-2.0
//
// The downloader tests' world: a throwaway data folder (with a space in its
// name), a fake Hub served through `HubClient`'s transport, and a fake `hf`
// (Tests/fixtures/downloads/fake-hf.py) installed as optiq's
// `bin/hf`. Nothing here reaches the network or mlx-bar's real data folder
// (plan §11, R29).

import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

/// What the fake Hub serves, and how it misbehaves. Shared with the
/// transport closure, so it's a lock-protected box.
final class FakeHubState: @unchecked Sendable {
    struct Repo {
        var folder: URL
        var commit: String
        var gated: String?
        /// Listed but not on disk: names and sizes, for check-only tests.
        var extraEntries: [(String, Int64)] = []
        /// Listed without their checksum (no oid, and no lfs oid).
        var withoutChecksum: Set<String> = []
    }

    private let lock = NSLock()
    private var _repos: [String: Repo] = [:]
    private var _networkDown = false
    private var _resolveStatus: (Int, [String: String])?
    private var _requests: [String] = []

    var repos: [String: Repo] { lock.withLock { _repos } }
    func setRepo(_ repo: String, _ r: Repo) { lock.withLock { _repos[repo] = r } }
    func modify(_ repo: String, _ change: (inout Repo) -> Void) {
        lock.withLock { if var r = _repos[repo] { change(&r); _repos[repo] = r } }
    }
    var networkDown: Bool {
        get { lock.withLock { _networkDown } }
        set { lock.withLock { _networkDown = newValue } }
    }
    /// Every resolve answers this, for gated-file cases.
    var resolveStatus: (Int, [String: String])? {
        get { lock.withLock { _resolveStatus } }
        set { lock.withLock { _resolveStatus = newValue } }
    }
    var requests: [String] { lock.withLock { _requests } }
    func record(_ r: String) { lock.withLock { _requests.append(r) } }
}

struct FakeDownloadWorld {
    let root: URL
    let data: URL
    let models: URL
    let logs: URL
    let runDir: URL
    let work: URL
    let hubDir: URL
    let control: URL
    let layout: EngineLayout
    let hub = FakeHubState()
    /// A path fragment unique to this world, to find its processes by.
    let marker: String

    static var fixtures: URL {
        EngineTestSupport.packageRoot.appendingPathComponent("Tests/fixtures/downloads", isDirectory: true)
    }
    static var memoryFixtures: URL {
        EngineTestSupport.packageRoot.appendingPathComponent("Tests/fixtures/memory", isDirectory: true)
    }

    init(installHF: Bool = true) throws {
        marker = "dl-\(UUID().uuidString.prefix(8))"
        root = try EngineTestSupport.tempDir(marker)
        data = root.appendingPathComponent("mlx bar data", isDirectory: true)
        models = data.appendingPathComponent("models", isDirectory: true)
        logs = data.appendingPathComponent("logs", isDirectory: true)
        runDir = data.appendingPathComponent("run", isDirectory: true)
        work = data.appendingPathComponent("downloads", isDirectory: true)
        hubDir = root.appendingPathComponent("hub", isDirectory: true)
        control = root.appendingPathComponent("control", isDirectory: true)
        layout = EngineLayout(enginesDir: data.appendingPathComponent("engines", isDirectory: true))
        for d in [data, models, logs, runDir, hubDir, control] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        if installHF { try installFakeHF() }
    }

    var hfPath: URL { layout.folder(.optiq, "0.8.2").appendingPathComponent("bin/hf") }

    func installFakeHF() throws {
        let bin = hfPath.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: hfPath)
        try FileManager.default.copyItem(at: Self.fixtures.appendingPathComponent("fake-hf.py"), to: hfPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hfPath.path)
        try layout.setCurrent(.optiq, folderName: "0.8.2")
        try writeHFConfig()
    }

    func writeHFConfig() throws {
        var hubMap: [String: String] = [:]
        for (repo, r) in hub.repos { hubMap[repo] = r.folder.path }
        let cfg: [String: Any] = ["hub": hubMap, "control": control.path]
        try JSONSerialization.data(withJSONObject: cfg).write(to: hfPath.deletingLastPathComponent().appendingPathComponent("fake-hf.json"))
    }

    // MARK: - Repos

    /// A small repo: the 9B's real config, a tokenizer config, a README and
    /// weights of `weightBytes` random bytes. Returns its commit.
    @discardableResult
    func addRepo(_ repo: String, weightBytes: Int = 2 * 1024 * 1024, extra: [String: Data] = [:], gated: String? = nil) throws -> String {
        let folder = hubDir.appendingPathComponent(repo.replacingOccurrences(of: "/", with: "__"), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = try Data(contentsOf: Self.memoryFixtures.appendingPathComponent("mlx-community--Qwen3.5-9B-4bit/config.json"))
        var files: [String: Data] = [
            "config.json": config,
            "tokenizer_config.json": Data(#"{"model_max_length": 262144}"#.utf8),
            "README.md": Data("---\nlicense: apache-2.0\n---\n# fake\n".utf8),
            "model.safetensors": Self.randomData(weightBytes),
        ]
        for (k, v) in extra { files[k] = v }
        for (rel, content) in files {
            let url = folder.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url)
        }
        let commit = Self.randomHex(40)
        hub.setRepo(repo, .init(folder: folder, commit: commit, gated: gated))
        if FileManager.default.fileExists(atPath: hfPath.deletingLastPathComponent().path) { try writeHFConfig() }
        return commit
    }

    static func randomData(_ n: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        return Data(bytes)
    }

    static func randomHex(_ n: Int) -> String {
        String((0..<n).map { _ in "0123456789abcdef".randomElement()! })
    }

    static func gitOID(_ data: Data) -> String {
        var h = Insecure.SHA1()
        h.update(data: Data("blob \(data.count)\0".utf8))
        h.update(data: data)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - The fake Hub

    var transport: HubTransport {
        let hub = self.hub
        return { request in
            let url = request.url!
            hub.record(url.path)
            if hub.networkDown { throw URLError(.notConnectedToInternet) }
            func respond(_ status: Int, _ body: Data = Data(), _ headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
                (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
            }
            let parts = url.path.split(separator: "/").map(String.init)
            if parts.first == "api", parts.count >= 6, parts[1] == "models" {
                let repo = "\(parts[2])/\(parts[3])"
                guard let r = hub.repos[repo] else {
                    return respond(401, Data(), ["X-Error-Message": "Invalid username or password."])
                }
                let rev = parts[5]
                let known = rev == r.commit || rev == "main"
                guard known else {
                    return respond(404, Data(), ["X-Error-Code": "RevisionNotFound", "X-Error-Message": "Invalid rev id: \(rev)"])
                }
                if parts[4] == "revision" {
                    let gated: Any = r.gated ?? false
                    let body = try JSONSerialization.data(withJSONObject: ["id": repo, "sha": r.commit, "gated": gated])
                    return respond(200, body)
                }
                if parts[4] == "tree" {
                    var entries: [[String: Any]] = []
                    let walker = FileManager.default.enumerator(at: r.folder, includingPropertiesForKeys: [.isRegularFileKey])!
                    for case let file as URL in walker {
                        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                        let rel = String(file.standardizedFileURL.path.dropFirst(r.folder.standardizedFileURL.path.count + 1))
                        let content = try Data(contentsOf: file)
                        var e: [String: Any] = ["type": "file", "path": rel, "size": content.count, "oid": FakeDownloadWorld.gitOID(content)]
                        if rel.hasSuffix(".safetensors") {
                            e["lfs"] = ["oid": FakeDownloadWorld.sha256(content), "size": content.count, "pointerSize": 134]
                        }
                        if r.withoutChecksum.contains(rel) {
                            e["oid"] = nil
                            if e["lfs"] != nil { e["lfs"] = ["size": content.count, "pointerSize": 134] }
                        }
                        entries.append(e)
                    }
                    for (path, size) in r.extraEntries {
                        entries.append(["type": "file", "path": path, "size": size, "oid": FakeDownloadWorld.randomHex(40)])
                    }
                    return respond(200, try JSONSerialization.data(withJSONObject: entries))
                }
            }
            if parts.count >= 5, parts[2] == "resolve" {
                if let (status, headers) = hub.resolveStatus { return respond(status, Data(), headers) }
                let repo = "\(parts[0])/\(parts[1])"
                guard let r = hub.repos[repo] else { return respond(404) }
                let rel = parts[4...].joined(separator: "/")
                guard let data = FileManager.default.contents(atPath: r.folder.appendingPathComponent(rel).path) else {
                    return respond(404, Data(), ["X-Error-Code": "EntryNotFound"])
                }
                return respond(200, data)
            }
            return respond(404)
        }
    }

    // MARK: - Downloader

    static let testBudget = MemoryBudget(gpuWorkingSetLimit: 11_840_000_000, physicalMemory: 17_179_869_184, reserve: 3_000_000_000)

    func options(
        parent: ProcessIdentity = .current,
        token: String? = nil,
        free: Int64? = nil,
        onComplete: @escaping @Sendable (URL, ModelReceipt) async -> Void = { _, _ in }
    ) -> DownloaderOptions {
        DownloaderOptions(
            modelsDir: models, workDir: work, logsDir: logs, engines: layout,
            supervisor: Supervisor(helperExecutable: EngineTestSupport.helperExecutable, runDir: runDir, parent: parent),
            hub: HubClient(transport: transport), token: token,
            freeSpace: { _ in free },
            budget: { FakeDownloadWorld.testBudget },
            pollInterval: .milliseconds(50),
            onComplete: onComplete,
            inheritedEnvironment: ["HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8",
                                   "HF_TOKEN": "hf_inherited_must_not_pass", "HF_HOME": "/must/not/pass"]
        )
    }

    func downloader(parent: ProcessIdentity = .current, token: String? = nil, free: Int64? = nil,
                    onComplete: @escaping @Sendable (URL, ModelReceipt) async -> Void = { _, _ in }) -> Downloader {
        Downloader(options: options(parent: parent, token: token, free: free, onComplete: onComplete))
    }

    // MARK: - Control

    func set(_ flag: String, _ content: String = "") {
        FileManager.default.createFile(atPath: control.appendingPathComponent(flag).path, contents: Data(content.utf8))
    }
    func clear(_ flag: String) { try? FileManager.default.removeItem(at: control.appendingPathComponent(flag)) }
    func exists(_ flag: String) -> Bool { FileManager.default.fileExists(atPath: control.appendingPathComponent(flag).path) }
    func read(_ flag: String) -> String { (try? String(contentsOf: control.appendingPathComponent(flag), encoding: .utf8)) ?? "" }

    /// The fake hf's pid from its last run, if it's still running.
    var liveHFPid: pid_t? {
        guard let pid = Int32(read("pid").trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return Darwin.kill(pid, 0) == 0 ? pid : nil
    }

    /// Every file under a folder, relative, hidden ones included.
    static func listing(_ dir: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: dir.path) else { return [] }
        return (walker.allObjects as? [String] ?? []).sorted()
    }

    func partial(_ repo: String) -> URL {
        models.appendingPathComponent(DownloadSafety.folderName(repo: repo) + ".partial", isDirectory: true)
    }
    func final(_ repo: String) -> URL {
        models.appendingPathComponent(DownloadSafety.folderName(repo: repo), isDirectory: true)
    }
}

/// Collects completion calls.
final class CompletionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(URL, ModelReceipt)] = []
    var calls: [(URL, ModelReceipt)] { lock.withLock { _calls } }
    func add(_ url: URL, _ r: ModelReceipt) { lock.withLock { _calls.append((url, r)) } }
}
