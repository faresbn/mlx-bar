// SPDX-License-Identifier: Apache-2.0
//
// Where each kind of model source lives by default (plan §4, research §6):
//
//   LM Studio            ~/.lmstudio/models
//   oMLX                 ~/.omlx/models, plus every folder in
//                        ~/.omlx/settings.json (`model.model_dirs`, and the
//                        older single `model.model_dir`)
//   Hugging Face cache   $HF_HUB_CACHE, else $HF_HOME/hub, else
//                        ~/.cache/huggingface/hub
//
// Read only. oMLX's settings.json also holds its API key in plain text
// (notes/omlx.md); only the model folder keys are read from it, and nothing
// from it is logged.

import Foundation

public struct SourceLocationCandidate: Hashable, Sendable {
    public let kind: SourceKind
    public let path: String
}

public enum SourceLocator {
    public static func lmStudioPath(home: URL) -> String {
        home.appendingPathComponent(".lmstudio/models").path
    }

    public static func omlxDefaultPath(home: URL) -> String {
        home.appendingPathComponent(".omlx/models").path
    }

    public static func omlxSettingsPath(home: URL) -> String {
        home.appendingPathComponent(".omlx/settings.json").path
    }

    public static func huggingFaceCachePath(home: URL, environment: [String: String]) -> String {
        if let cache = environment["HF_HUB_CACHE"], !cache.isEmpty {
            return expand(cache, home: home)
        }
        if let hfHome = environment["HF_HOME"], !hfHome.isEmpty {
            return (expand(hfHome, home: home) as NSString).appendingPathComponent("hub")
        }
        return home.appendingPathComponent(".cache/huggingface/hub").path
    }

    /// The model folders oMLX's settings name, in its order. Empty when the
    /// file is missing or unreadable.
    public static func omlxSettingsFolders(home: URL) -> [String] {
        guard let settings = RegistryFiles.readJSONObject(omlxSettingsPath(home: home)),
              let model = settings["model"] as? [String: Any]
        else { return [] }
        var out: [String] = []
        if let dirs = model["model_dirs"] as? [String] { out += dirs }
        if let dir = model["model_dir"] as? String, !dir.isEmpty { out.append(dir) }
        return out.map { expand($0, home: home) }
    }

    /// Every default location, whether or not it exists, de-duplicated.
    public static func candidates(home: URL, environment: [String: String]) -> [SourceLocationCandidate] {
        var list: [SourceLocationCandidate] = [SourceLocationCandidate(kind: .lmStudio, path: lmStudioPath(home: home))]
        list.append(SourceLocationCandidate(kind: .omlx, path: omlxDefaultPath(home: home)))
        for dir in omlxSettingsFolders(home: home) { list.append(SourceLocationCandidate(kind: .omlx, path: dir)) }
        list.append(SourceLocationCandidate(kind: .huggingFaceCache, path: huggingFaceCachePath(home: home, environment: environment)))

        var seen = Set<String>()
        return list.filter { seen.insert(RegistryFiles.realPath($0.path) ?? standardized($0.path)).inserted }
    }

    static func expand(_ path: String, home: URL) -> String {
        if path == "~" { return home.path }
        if path.hasPrefix("~/") { return home.appendingPathComponent(String(path.dropFirst(2))).path }
        return standardized(path)
    }

    static func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
