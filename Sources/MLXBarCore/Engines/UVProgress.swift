// SPDX-License-Identifier: Apache-2.0
//
// Install progress, per step, read from uv's output (plan §3).
//
// uv writes plain lines when its output isn't a terminal (seen in research's
// install logs, 2026-10-12 and 2026-11-15):
//
//   Resolved 70 packages in 4.50s
//   Downloading mlx-metal (64.5MiB)          one per large package
//    Downloaded mlx-metal
//   Prepared 70 packages in 3m 01s
//   Installed 70 packages in 1.52s
//    + mlx==0.32.4                           one per package
//   error: Failed to download `mlx-metal==0.32.4`
//     Caused by: …
//
// So the steps mlx-bar shows are Downloading (with a count and the bytes
// announced so far), Installing, and Checking (its own verification).

import Foundation

public enum InstallStep: String, Sendable, Equatable, Codable {
    case preparing
    case downloading
    case installing
    case checking
    case finishing

    /// What Settings shows.
    public var title: String {
        switch self {
        case .preparing: return "Preparing…"
        case .downloading: return "Downloading…"
        case .installing: return "Installing…"
        case .checking: return "Checking…"
        case .finishing: return "Finishing…"
        }
    }
}

public struct InstallProgress: Sendable, Equatable {
    public var step: InstallStep
    /// A short line: the package being downloaded, say.
    public var detail: String
    /// Packages done in this step, and the total when uv has said it.
    public var completed: Int
    public var total: Int?
    /// Bytes of the downloads uv has announced, and of those finished.
    public var bytesAnnounced: Int64
    public var bytesDone: Int64

    public init(step: InstallStep, detail: String = "", completed: Int = 0, total: Int? = nil,
                bytesAnnounced: Int64 = 0, bytesDone: Int64 = 0) {
        self.step = step
        self.detail = detail
        self.completed = completed
        self.total = total
        self.bytesAnnounced = bytesAnnounced
        self.bytesDone = bytesDone
    }

    /// 0…1 when it can be told.
    public var fraction: Double? {
        switch step {
        case .downloading where bytesAnnounced > 0: return Double(bytesDone) / Double(bytesAnnounced)
        case .installing: if let t = total, t > 0 { return min(1, Double(completed) / Double(t)) }; return nil
        default: return nil
        }
    }
}

/// Folds uv's output lines into progress. Not thread-safe: one per command.
public struct UVProgressParser: Sendable {
    public private(set) var progress = InstallProgress(step: .preparing)
    /// The first `error:` line, and the package it names, if any.
    public private(set) var errorLine: String?
    public private(set) var errorPackage: String?
    private var announced: [String: Int64] = [:]
    private var resolved: Int?

    public init() {}

    /// Returns true when the progress changed.
    @discardableResult
    public mutating func consume(_ rawLine: String) -> Bool {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { return false }
        if line.hasPrefix("error:") {
            if errorLine == nil {
                errorLine = line
                errorPackage = Self.firstBackticked(line).map(Self.packageName)
            }
            return false
        }
        if errorLine != nil, line.lowercased().hasPrefix("caused by:") || line.hasPrefix("cause:") {
            // uv's reason comes in these lines ("Hash mismatch for …").
            errorLine = (errorLine ?? "") + " — " + line
            if errorPackage == nil { errorPackage = Self.firstBackticked(line).map(Self.packageName) }
            return false
        }
        if let n = Self.leadingCount(line, prefix: "Resolved ") {
            resolved = n
            progress.total = n
            return true
        }
        if line.hasPrefix("Downloading ") {
            // "Downloading mlx-metal (64.5MiB)"; Python's download says
            // "Downloading cpython-3.13.16-… (download) (24.1MiB)".
            let body = line.dropFirst("Downloading ".count)
            let name = String(body.split(separator: " ").first ?? "")
            let size = Self.size(in: String(body))
            announced[name] = size
            progress.step = .downloading
            progress.detail = "Downloading \(name)"
            progress.bytesAnnounced = announced.values.reduce(0, +)
            return true
        }
        if line.hasPrefix("Downloaded ") {
            let name = String(line.dropFirst("Downloaded ".count).split(separator: " ").first ?? "")
            progress.step = .downloading
            progress.completed += 1
            progress.bytesDone += announced[name] ?? 0
            progress.detail = "Downloaded \(name)"
            return true
        }
        if Self.leadingCount(line, prefix: "Prepared ") != nil {
            progress = InstallProgress(step: .installing, detail: "Installing packages", completed: 0, total: resolved)
            return true
        }
        if line.hasPrefix("+ ") {
            if progress.step != .installing {
                progress = InstallProgress(step: .installing, detail: "", completed: 0, total: resolved)
            }
            progress.completed += 1
            progress.detail = "Installed \(line.dropFirst(2))"
            return true
        }
        if let n = Self.leadingCount(line, prefix: "Installed ") {
            progress.step = .installing
            progress.completed = n
            progress.total = n
            progress.detail = "Installed \(n) packages"
            return true
        }
        return false
    }

    static func leadingCount(_ line: String, prefix: String) -> Int? {
        guard line.hasPrefix(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count).split(separator: " ")
        guard rest.count >= 2, rest[1].hasPrefix("package") else { return nil }
        return Int(rest[0])
    }

    /// "(64.5MiB)" → bytes. The last parenthesised size wins.
    static func size(in text: String) -> Int64 {
        var result: Int64 = 0
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
            let inner = rest[rest.index(after: open)..<close]
            let units: [(String, Double)] = [("GiB", 1_073_741_824), ("MiB", 1_048_576), ("KiB", 1024), ("B", 1)]
            for (u, mult) in units where inner.hasSuffix(u) {
                if let v = Double(inner.dropLast(u.count)) { result = Int64(v * mult) }
                break
            }
            rest = rest[rest.index(after: close)...]
        }
        return result
    }

    static func firstBackticked(_ line: String) -> String? {
        guard let a = line.firstIndex(of: "`") else { return nil }
        let after = line.index(after: a)
        guard let b = line[after...].firstIndex(of: "`") else { return nil }
        return String(line[after..<b])
    }

    /// "mlx-metal==0.32.4" or "mlx-lm @ file://…" → "mlx-metal".
    static func packageName(_ requirement: String) -> String {
        var name = requirement
        for sep in ["==", " @ ", "@", " ", ">=", "<"] {
            if let r = name.range(of: sep) { name = String(name[..<r.lowerBound]) }
        }
        return EngineLock.normalise(name)
    }
}
