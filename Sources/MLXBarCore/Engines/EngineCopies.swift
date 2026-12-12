// SPDX-License-Identifier: Apache-2.0
//
// Other copies of optiq and oMLX on the Mac (plan §3, "One copy of each
// engine"; §11, R6).
//
// Settings → Engines lists each one found, with its size, and offers what's
// safe for that kind of copy:
//   • self-contained copies (oMLX's Mac app, a virtual environment in
//     ~/.venvs) can be moved to the Trash, after a confirmation for each;
//   • copies a package manager owns (Homebrew, pip, pipx, uv tools) are never
//     trashed, because that breaks the manager's own records. mlx-bar shows
//     the command that uninstalls them instead.
// Nothing is removed automatically.
//
// Never treated as a copy: ~/.omlx, which holds oMLX's settings and your
// models; mlx-bar's own data folder; and the research scratch folder.
//
// Before anything moves, the exact path is checked again: it must still be
// the same folder (same file id), not a link, still found by a fresh scan as
// a trashable copy, and outside every protected folder. Everything goes to
// the Trash, so it's recoverable.

import Foundation

public struct EngineCopy: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case omlxApp
        case virtualEnvironment
        case homebrew
        case pip
        case pipx
        case uvTool
    }

    public enum Removal: Sendable, Equatable {
        case moveToTrash
        /// Run this in Terminal; mlx-bar never trashes these.
        case command(String)
    }

    public var id: String { path.path }
    public var engine: EngineID
    public var kind: Kind
    /// The folder that is the copy (a venv, an app, a Cellar entry, a
    /// dist-info for pip copies).
    public var path: URL
    public var sizeBytes: Int64
    public var removal: Removal
    /// The file id when found, so a swap before the move is caught.
    var fileID: UInt64

    public var summary: String {
        switch kind {
        case .omlxApp: return "oMLX's Mac app"
        case .virtualEnvironment: return "\(engine.displayName) in a virtual environment"
        case .homebrew: return "\(engine.displayName) installed with Homebrew"
        case .pip: return "\(engine.displayName) installed with pip"
        case .pipx: return "\(engine.displayName) installed with pipx"
        case .uvTool: return "\(engine.displayName) installed as a uv tool"
        }
    }
}

public enum EngineCopyError: Error, Equatable, CustomStringConvertible {
    case notTrashable(String)
    case changed(String)
    case protected(String)

    public var description: String {
        switch self {
        case .notTrashable(let p): return "\(p) is managed by a package manager; use its uninstall command"
        case .changed(let p): return "\(p) changed since it was found, so it wasn't moved"
        case .protected(let p): return "\(p) is never moved by mlx-bar"
        }
    }
}

public struct EngineCopyFinder: Sendable {
    public var home: URL
    public var applicationDirs: [URL]
    public var homebrewPrefixes: [URL]
    /// Never reported or moved.
    public var protectedDirs: [URL]
    /// Moves to the Trash; tests replace it.
    public var trash: @Sendable (URL) throws -> Void

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationDirs: [URL]? = nil,
        homebrewPrefixes: [URL] = [URL(fileURLWithPath: "/opt/homebrew"), URL(fileURLWithPath: "/usr/local")],
        protectedDirs: [URL]? = nil,
        trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) {
        self.home = home
        self.applicationDirs = applicationDirs ?? [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        self.homebrewPrefixes = homebrewPrefixes
        self.protectedDirs = protectedDirs ?? [
            home.appendingPathComponent(".omlx"),
            AppPaths.baseDir,
            home.appendingPathComponent("Library/Application Support/mlx-bar-research"),
        ]
        self.trash = trash
    }

    /// Package names by engine, as pip, pipx and uv know them.
    static let distributions: [EngineID: [String]] = [.optiq: ["mlx-optiq"], .omlx: ["omlx"]]

    // MARK: - Finding

    public func find() -> [EngineCopy] {
        var found: [EngineCopy] = []
        let fm = FileManager.default

        // oMLX's Mac app carries its own Python.
        for dir in applicationDirs {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasSuffix(".app") {
                let app = dir.appendingPathComponent(name)
                if isOMLXApp(app) { add(&found, .omlx, .omlxApp, app, .moveToTrash) }
            }
        }

        // Homebrew formulas.
        for prefix in homebrewPrefixes {
            let cellar = prefix.appendingPathComponent("Cellar")
            for (engine, formulas) in [(EngineID.optiq, ["mlx-optiq", "optiq"]), (.omlx, ["omlx"])] {
                for f in formulas where fm.fileExists(atPath: cellar.appendingPathComponent(f).path) {
                    add(&found, engine, .homebrew, cellar.appendingPathComponent(f),
                        .command("brew uninstall \(f)"))
                }
            }
            // pip into Homebrew's Python.
            for site in sitePackages(in: prefix.appendingPathComponent("lib")) {
                findPip(&found, site: site, pythonBin: prefix.appendingPathComponent("bin").path)
            }
        }

        // pip --user and python.org's Python.
        let userPython = home.appendingPathComponent("Library/Python")
        for v in (try? fm.contentsOfDirectory(atPath: userPython.path)) ?? [] {
            // ~/Library/Python/3.13/lib/python/site-packages
            let site = userPython.appendingPathComponent(v).appendingPathComponent("lib/python/site-packages")
            findPip(&found, site: site, pythonBin: nil)
        }
        let framework = URL(fileURLWithPath: "/Library/Frameworks/Python.framework/Versions")
        for v in (try? fm.contentsOfDirectory(atPath: framework.path)) ?? [] {
            for site in sitePackages(in: framework.appendingPathComponent(v).appendingPathComponent("lib")) {
                findPip(&found, site: site, pythonBin: framework.appendingPathComponent(v).appendingPathComponent("bin").path)
            }
        }

        // pipx and uv tools.
        for venvs in [home.appendingPathComponent(".local/pipx/venvs"), home.appendingPathComponent(".local/share/pipx/venvs")] {
            for (engine, names) in Self.distributions {
                for n in names where fm.fileExists(atPath: venvs.appendingPathComponent(n).path) {
                    add(&found, engine, .pipx, venvs.appendingPathComponent(n), .command("pipx uninstall \(n)"))
                }
            }
        }
        let uvTools = home.appendingPathComponent(".local/share/uv/tools")
        for (engine, names) in Self.distributions {
            for n in names where fm.fileExists(atPath: uvTools.appendingPathComponent(n).path) {
                add(&found, engine, .uvTool, uvTools.appendingPathComponent(n), .command("uv tool uninstall \(n)"))
            }
        }

        // Virtual environments in ~/.venvs.
        let venvs = home.appendingPathComponent(".venvs")
        for name in (try? fm.contentsOfDirectory(atPath: venvs.path)) ?? [] {
            let venv = venvs.appendingPathComponent(name)
            for site in sitePackages(in: venv.appendingPathComponent("lib")) {
                for engine in installedEngines(site: site) {
                    add(&found, engine, .virtualEnvironment, venv, .moveToTrash)
                }
            }
        }
        return found
    }

    private func add(_ list: inout [EngineCopy], _ engine: EngineID, _ kind: EngineCopy.Kind, _ path: URL, _ removal: EngineCopy.Removal) {
        let p = path.standardizedFileURL
        guard !isProtected(p), !list.contains(where: { $0.path == p && $0.engine == engine }),
              let id = Self.fileID(p) else { return }
        list.append(EngineCopy(engine: engine, kind: kind, path: p, sizeBytes: EngineLayout.allocatedSize(of: p),
                               removal: removal, fileID: id))
    }

    /// pip copies: a `<name>-<version>.dist-info` in a shared site-packages.
    /// `python` is the folder holding that Python's executables, or nil to
    /// name it by version only.
    private func findPip(_ list: inout [EngineCopy], site: URL, pythonBin: String?) {
        let fm = FileManager.default
        var pyName = site.deletingLastPathComponent().lastPathComponent   // "python3.13"
        if pyName == "python" {   // pip --user: ~/Library/Python/3.13/lib/python/site-packages
            pyName = "python" + site.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
        }
        let py = pythonBin.map { "\($0)/\(pyName)" } ?? pyName
        for name in (try? fm.contentsOfDirectory(atPath: site.path)) ?? [] where name.hasSuffix(".dist-info") {
            let dist = EngineLock.normalise(String(name.dropLast(".dist-info".count).split(separator: "-").first ?? ""))
            for (engine, names) in Self.distributions where names.contains(dist) {
                add(&list, engine, .pip, site.appendingPathComponent(name), .command("\(py) -m pip uninstall \(dist)"))
            }
        }
    }

    private func sitePackages(in lib: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? [])
            .filter { $0.hasPrefix("python3") }
            .map { lib.appendingPathComponent($0).appendingPathComponent("site-packages") }
    }

    private func installedEngines(site: URL) -> [EngineID] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: site.path)) ?? []
        let dists = Set(names.filter { $0.hasSuffix(".dist-info") }.map {
            EngineLock.normalise(String($0.dropLast(".dist-info".count).split(separator: "-").first ?? ""))
        })
        return EngineID.installable.filter { e in Self.distributions[e]!.contains { dists.contains($0) } }
    }

    private func isOMLXApp(_ app: URL) -> Bool {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        if let data = try? Data(contentsOf: plist),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            let id = info["CFBundleIdentifier"] as? String ?? ""
            let name = info["CFBundleName"] as? String ?? ""
            return id.hasPrefix("app.omlx") || name.caseInsensitiveCompare("oMLX") == .orderedSame
        }
        return app.lastPathComponent.caseInsensitiveCompare("oMLX.app") == .orderedSame
    }

    func isProtected(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        return protectedDirs.contains { dir in
            let d = dir.standardizedFileURL.resolvingSymlinksInPath().path
            return p == d || p.hasPrefix(d + "/") || d.hasPrefix(p + "/")
        }
    }

    static func fileID(_ url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_ino) ^ (UInt64(UInt32(bitPattern: st.st_dev)) << 40)
    }

    // MARK: - Moving to the Trash

    /// Re-checks the exact path, then moves the copy to the Trash.
    public func moveToTrash(_ copy: EngineCopy) throws {
        let p = copy.path.standardizedFileURL
        guard copy.removal == .moveToTrash else { throw EngineCopyError.notTrashable(p.path) }
        // Never follow a link: the copy itself must still be a real folder.
        var st = stat()
        guard lstat(p.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw EngineCopyError.changed(p.path) }
        guard !isProtected(p) else { throw EngineCopyError.protected(p.path) }
        guard Self.fileID(p) == copy.fileID else { throw EngineCopyError.changed(p.path) }
        guard find().contains(where: { $0.path == p && $0.removal == .moveToTrash && $0.fileID == copy.fileID }) else {
            throw EngineCopyError.changed(p.path)
        }
        try trash(p)
    }
}
