// SPDX-License-Identifier: Apache-2.0
//
// The engine lock files mlx-bar carries, `<engine>-<version>.lock.txt`
// (written by Scripts/lock-engines.sh), and the catalog of them.
//
// A lock is uv's hash-locked requirements format with a header of
// `# mlx-bar-<key>: <value>` lines: the engine, its version, the Python it
// needs, its entry point, a disk estimate for the free-space check (R18) and
// the modules imported to check the install loads. Optional
// `# mlx-bar-alternate: <name>==<version> --hash=sha256:…` lines name the
// first fallback for a package whose binary won't load (research §5).
//
// Packages the app carries itself (oMLX's wheel and its git-only
// dependencies) are written `file://{MLXBAR_ENGINE_ASSETS}/…`; `resolved`
// replaces the token with the app's engines folder.

import Foundation

public struct EngineLockEntry: Sendable, Equatable {
    /// Normalised name: lower case, `_` and `.` as `-`.
    public var name: String
    /// `==` version, or nil for a URL entry.
    public var version: String?
    public var url: String?
    public var hashes: [String]
}

public struct EngineLock: Sendable, Equatable {
    public static let assetsToken = "{MLXBAR_ENGINE_ASSETS}"

    public var engine: EngineID
    public var version: String
    public var python: String
    public var executable: String
    public var diskEstimateBytes: Int64
    public var verifyImports: [String]
    /// Fallback versions by package name: the full requirement line.
    public var alternates: [String: String]
    public var entries: [EngineLockEntry]
    /// The file's text, as written.
    public var text: String
    public var sourceURL: URL?

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingHeader(String)
        case badHeader(String)
        case unhashed(String)
        case noEntries

        public var description: String {
            switch self {
            case .missingHeader(let k): return "the lock file has no mlx-bar-\(k) line"
            case .badHeader(let k): return "the lock file's mlx-bar-\(k) line can't be read"
            case .unhashed(let n): return "\(n) has no hash in the lock file"
            case .noEntries: return "the lock file lists no packages"
            }
        }
    }

    public static func normalise(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "_", with: "-").replacingOccurrences(of: ".", with: "-")
    }

    public init(text: String, sourceURL: URL? = nil) throws {
        var header: [String: String] = [:]
        var alternates: [String: String] = [:]
        var entries: [EngineLockEntry] = []
        var current: EngineLockEntry?

        func flush() throws {
            guard let e = current else { return }
            if e.hashes.isEmpty { throw ParseError.unhashed(e.name) }
            entries.append(e)
            current = nil
        }

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("# mlx-bar-") {
                let body = line.dropFirst("# mlx-bar-".count)
                guard let colon = body.firstIndex(of: ":") else { continue }
                let key = String(body[..<colon])
                let value = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if key == "alternate" {
                    let name = value.split(separator: "=").first.map { EngineLock.normalise(String($0)) } ?? ""
                    if !name.isEmpty { alternates[name] = value }
                } else {
                    header[key] = value
                }
                continue
            }
            if line.isEmpty || line.hasPrefix("#") { continue }
            // Strip a trailing comment (`--annotation-style line`) and the
            // continuation backslash.
            var content = line
            if let hashMark = content.range(of: "  #") ?? content.range(of: " # ") {
                content = String(content[..<hashMark.lowerBound])
            }
            content = content.trimmingCharacters(in: .whitespaces)
            if content.hasSuffix("\\") { content = String(content.dropLast()).trimmingCharacters(in: .whitespaces) }
            if content.isEmpty { continue }

            if content.hasPrefix("--hash=") {
                current?.hashes.append(String(content.dropFirst("--hash=".count)))
                continue
            }
            // A new requirement; any --hash on the same line belongs to it.
            try flush()
            let parts = content.components(separatedBy: " --hash=")
            let req = parts[0].trimmingCharacters(in: .whitespaces)
            var entry: EngineLockEntry
            if let at = req.range(of: " @ ") {
                entry = EngineLockEntry(
                    name: EngineLock.normalise(String(req[..<at.lowerBound])), version: nil,
                    url: String(req[at.upperBound...]).trimmingCharacters(in: .whitespaces), hashes: [])
            } else if let eq = req.range(of: "==") {
                var name = String(req[..<eq.lowerBound])
                if let bracket = name.firstIndex(of: "[") { name = String(name[..<bracket]) }
                let version = String(req[eq.upperBound...]).components(separatedBy: ";")[0]
                    .trimmingCharacters(in: .whitespaces)
                entry = EngineLockEntry(name: EngineLock.normalise(name), version: version, url: nil, hashes: [])
            } else {
                entry = EngineLockEntry(name: EngineLock.normalise(req), version: nil, url: nil, hashes: [])
            }
            entry.hashes = parts.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            current = entry
        }
        try flush()
        guard !entries.isEmpty else { throw ParseError.noEntries }

        func need(_ key: String) throws -> String {
            guard let v = header[key], !v.isEmpty else { throw ParseError.missingHeader(key) }
            return v
        }
        guard let engine = EngineID(rawValue: try need("engine")), EngineID.installable.contains(engine) else {
            throw ParseError.badHeader("engine")
        }
        guard let estimate = Int64(try need("disk-estimate-bytes")) else { throw ParseError.badHeader("disk-estimate-bytes") }
        self.engine = engine
        self.version = try need("version")
        self.python = try need("python")
        self.executable = try need("executable")
        self.diskEstimateBytes = estimate
        self.verifyImports = (header["verify-imports"] ?? "").split(separator: " ").map(String.init)
        self.alternates = alternates
        self.entries = entries
        self.text = text
        self.sourceURL = sourceURL
    }

    public init(contentsOf url: URL) throws {
        try self.init(text: try String(contentsOf: url, encoding: .utf8), sourceURL: url)
    }

    public func entry(named name: String) -> EngineLockEntry? {
        let n = EngineLock.normalise(name)
        return entries.first { $0.name == n }
    }

    /// Asset files the lock takes from the app's engines folder, relative to
    /// it.
    public var assetPaths: [String] {
        let prefix = "file://\(EngineLock.assetsToken)/"
        return entries.compactMap { e in
            guard let url = e.url, url.hasPrefix(prefix) else { return nil }
            return String(url.dropFirst(prefix.count)).removingPercentEncoding
        }
    }

    /// The lock's text with the assets token pointing at `assetsDir`.
    public func resolved(assetsDir: URL) -> String {
        let path = assetsDir.standardizedFileURL.path
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return text.replacingOccurrences(of: EngineLock.assetsToken, with: encoded)
    }

    /// The text uv gets: resolved, with mlx-bar's own header lines dropped.
    public func requirementsText(assetsDir: URL) -> String {
        resolved(assetsDir: assetsDir)
            .components(separatedBy: "\n")
            .filter { !$0.hasPrefix("# mlx-bar-") }
            .joined(separator: "\n")
    }

    /// One package's requirement, with its hashes, as uv takes it.
    public func requirementLine(for name: String, assetsDir: URL) -> String? {
        guard let e = entry(named: name) else { return nil }
        let base: String
        if let url = e.url {
            base = "\(e.name) @ \(url.replacingOccurrences(of: EngineLock.assetsToken, with: assetsDir.standardizedFileURL.path))"
        } else if let v = e.version {
            base = "\(e.name)==\(v)"
        } else {
            return nil
        }
        return ([base] + e.hashes.map { "--hash=\($0)" }).joined(separator: " ")
    }
}

// MARK: - Versions

/// Dotted versions compared numerically, part by part: 0.8.10 > 0.8.2. A
/// part that isn't a number compares as text after numbers.
public func engineVersionCompare(_ a: String, _ b: String) -> ComparisonResult {
    let pa = a.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" })
    let pb = b.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" })
    for i in 0..<max(pa.count, pb.count) {
        guard i < pa.count else { return .orderedAscending }
        guard i < pb.count else { return .orderedDescending }
        let x = String(pa[i]), y = String(pb[i])
        switch (Int(x), Int(y)) {
        case let (xi?, yi?): if xi != yi { return xi < yi ? .orderedAscending : .orderedDescending }
        case (_?, nil): return .orderedAscending
        case (nil, _?): return .orderedDescending
        default: if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
    }
    return .orderedSame
}

// MARK: - Catalog

/// The locks the app carries, and where their assets are.
public struct EngineCatalog: Sendable {
    public let locks: [EngineLock]
    /// The app's engines folder: uv and the carried wheels.
    public let assetsDir: URL

    public init(locks: [EngineLock], assetsDir: URL) {
        self.locks = locks
        self.assetsDir = assetsDir
    }

    /// Every `<engine>-<version>.lock.txt` in the folders. A lock that doesn't
    /// parse is skipped, so one bad file can't hide the others.
    public init(lockDirs: [URL], assetsDir: URL) {
        var found: [EngineLock] = []
        for dir in lockDirs {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            for name in names where name.hasSuffix(".lock.txt") {
                if let lock = try? EngineLock(contentsOf: dir.appendingPathComponent(name)) {
                    found.append(lock)
                }
            }
        }
        self.init(locks: found, assetsDir: assetsDir)
    }

    /// The app bundle's: `Contents/Resources/engines/`.
    public static func bundled(_ bundle: Bundle = .main) -> EngineCatalog {
        let dir = (bundle.resourceURL ?? bundle.bundleURL).appendingPathComponent("engines", isDirectory: true)
        return EngineCatalog(lockDirs: [dir], assetsDir: dir)
    }

    public var uvExecutable: URL { assetsDir.appendingPathComponent("uv") }

    /// The versions carried for an engine, newest first.
    public func versions(of engine: EngineID) -> [String] {
        locks.filter { $0.engine == engine }.map(\.version)
            .sorted { engineVersionCompare($0, $1) == .orderedDescending }
    }

    public func lock(_ engine: EngineID, version: String) -> EngineLock? {
        locks.first { $0.engine == engine && $0.version == version }
    }

    /// What a fresh install gets: the newest carried version.
    public func current(_ engine: EngineID) -> EngineLock? {
        versions(of: engine).first.flatMap { lock(engine, version: $0) }
    }

    /// The newest carried version older than `version`: what Roll back
    /// installs. Nil on a first release, which hides the button.
    public func previous(_ engine: EngineID, before version: String) -> EngineLock? {
        versions(of: engine).first { engineVersionCompare($0, version) == .orderedAscending }
            .flatMap { lock(engine, version: $0) }
    }

    /// Carried files a lock needs that aren't there.
    public func missingAssets(for lock: EngineLock) -> [String] {
        var missing = lock.assetPaths.filter {
            !FileManager.default.fileExists(atPath: assetsDir.appendingPathComponent($0).path)
        }
        if !FileManager.default.isExecutableFile(atPath: uvExecutable.path) { missing.insert("uv", at: 0) }
        return missing
    }
}
