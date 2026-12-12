// SPDX-License-Identifier: Apache-2.0
//
// The checks that keep a download inside its folder (plan §11, R4, R22) and
// say when a repo carries code (R3), before anything is written.
//
// A listed file name must be a plain relative path: no leading "/", no "~",
// no "." or ".." component, no empty component, no backslash, no control
// characters, each component at most 255 bytes. Two names that differ only
// in case are refused, because the Mac's disk would make them one file. Two
// names are reserved: mlx-bar's receipt, `mlx-bar.json`, which a repo could
// otherwise overwrite, and anything under `.cache/`, where `hf` keeps its
// bookkeeping.

import Foundation

public enum DownloadSafety {
    static let reserved = FolderInspector.receiptName.lowercased()

    /// Hub names: letters, digits, "-", "_" and "."; not starting with "."
    /// or "-"; no "--" or ".." (the Hub refuses those too, and "--" is
    /// mlx-bar's folder separator).
    static func isHubNamePart(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 96, !s.hasPrefix("."), !s.hasPrefix("-"),
              !s.contains("--"), !s.contains("..") else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c.value < 128 && CharacterSet.alphanumerics.contains(c)) || c == "-" || c == "_" || c == "."
        }
    }

    public static func isRepo(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 2 && parts.allSatisfy(isHubNamePart)
    }

    /// A branch, tag or commit mlx-bar will send: no slashes or spaces.
    public static func isRevision(_ rev: String) -> Bool {
        !rev.isEmpty && rev.count <= 128 && !rev.hasPrefix(".") && !rev.contains("..")
            && rev.unicodeScalars.allSatisfy { c in
                (c.value < 128 && CharacterSet.alphanumerics.contains(c)) || c == "-" || c == "_" || c == "."
            }
    }

    public static func isCommit(_ s: String) -> Bool { isHex(s, count: 40) }

    static func isHex(_ s: String, count: Int) -> Bool {
        s.utf8.count == count && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// `mlx-community/Qwen3.5-9B-4bit` → `mlx-community--Qwen3.5-9B-4bit`.
    public static func folderName(repo: String) -> String {
        repo.replacingOccurrences(of: "/", with: "--")
    }

    public static let partialSuffix = ".partial"

    /// One listed name is safe to write under the folder.
    public static func isSafeFileName(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 1024, !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.contains("\\") else { return false }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        for c in components {
            if c.isEmpty || c == "." || c == ".." || c.utf8.count > 255 { return false }
        }
        let lower = path.lowercased()
        if lower == reserved || lower == ".cache" || lower.hasPrefix(".cache/") { return false }
        return true
    }

    /// Every name safe, and no two the same ignoring case (nor a file that is
    /// also another file's folder).
    static func checkNames(_ paths: [String]) throws(DownloadError) {
        var seen: [String: String] = [:]
        for p in paths {
            guard isSafeFileName(p) else { throw .unsafeFileName(p) }
            let key = p.lowercased()
            if let other = seen[key] { throw .unsafeFileName("\(p) (the same as \(other), ignoring case)") }
            seen[key] = p
        }
        var folders = Set<String>()
        for p in paths {
            var parts = p.lowercased().split(separator: "/").map(String.init)
            parts.removeLast()
            var prefix = ""
            for part in parts {
                prefix = prefix.isEmpty ? part : prefix + "/" + part
                folders.insert(prefix)
            }
        }
        if let clash = paths.first(where: { folders.contains($0.lowercased()) }) {
            throw .unsafeFileName("\(clash) (also a folder in the same repo)")
        }
    }

    // MARK: - Code (R3)

    /// The same rule the registry applies to a folder (FolderInspector): any
    /// `.py` file, or an `auto_map` key at the top of a top-level JSON file.
    static func codeWarning(files: [HubFile], json: [String: Data]) -> DownloadWarning? {
        let py = files.map(\.path).filter { $0.lowercased().hasSuffix(".py") }.sorted()
        var autoMap: [String] = []
        for (name, data) in json.sorted(by: { $0.key < $1.key }) {
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["auto_map"] != nil {
                autoMap.append(name)
            }
        }
        // A top-level JSON too large to read can't be cleared.
        let unread = files.filter { !$0.path.contains("/") && $0.path.hasSuffix(".json") && json[$0.path] == nil }
            .map(\.path).filter { FolderInspector.autoMapFiles.contains($0) }
        autoMap += unread.map { "\($0) (too large to check)" }
        guard !py.isEmpty || !autoMap.isEmpty else { return nil }
        return .containsCode(pythonFiles: py, autoMapIn: autoMap)
    }

    // MARK: - Memory (the fit)

    /// The model's reservation inputs from the Hub's files, as
    /// `ModelMemorySpec.read` would compute them once downloaded: every
    /// weight file counts, side-cars included.
    static func memorySpec(files: [HubFile], json: [String: Data]) -> ModelMemorySpec? {
        guard let data = json["config.json"],
              let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let kvPlan = json["kv_config.json"].flatMap(ModelMemorySpec.kvPlan(fromJSON:))
        var spec = ModelMemorySpec.cache(fromConfig: config, kvPlan: kvPlan)
        spec.weightBytes = files.filter { f in
            let name = (f.path as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension.lowercased()
            guard ModelMemorySpec.weightExtensions.contains(ext) else { return false }
            return ext != "bin" || name.hasPrefix("pytorch_model")
        }.reduce(0) { $0 + $1.size }
        return spec.weightBytes > 0 ? spec : nil
    }
}
