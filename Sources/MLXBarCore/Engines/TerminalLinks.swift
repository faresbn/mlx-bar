// SPDX-License-Identifier: Apache-2.0
//
// "Make available in Terminal" (plan §3; §11, R7), like VS Code's "Install
// 'code' command".
//
// It writes two tiny launchers in engines/bin/, `optiq` and `omlx`, that run
// whichever version `current` names, and links them into a folder on your
// PATH, `~/.local/bin` by default, only after you click. The launchers stay
// valid across updates and repairs, which change the version folder.
//
// It never overwrites anything already in that folder: an existing file or a
// link to something else is left alone and reported. If the folder isn't on
// your PATH, it says so and gives the one line to add. Removing takes away
// only links that point at mlx-bar's launchers.

import Foundation

public struct TerminalLinkStatus: Sendable, Equatable {
    public var binDir: URL
    /// Engines linked to mlx-bar's launchers.
    public var linked: [EngineID]
    /// Names already taken in binDir by something else, with what's there.
    public var conflicts: [EngineID: String]
    /// nil when it couldn't be told.
    public var binDirOnPATH: Bool?
    /// What to add to ~/.zprofile when binDir isn't on PATH.
    public var pathLine: String
}

public struct TerminalLinks: Sendable {
    public let layout: EngineLayout
    public let binDir: URL
    /// The user's login-shell PATH. Default: asked of the login shell, under
    /// the helper with a time limit.
    public var pathProvider: @Sendable () async -> String?

    public static var defaultBinDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
    }

    public init(layout: EngineLayout = EngineLayout(), binDir: URL = TerminalLinks.defaultBinDir,
                pathProvider: (@Sendable () async -> String?)? = nil, supervisor: Supervisor? = nil) {
        self.layout = layout
        self.binDir = binDir
        let sup = supervisor
        self.pathProvider = pathProvider ?? { await TerminalLinks.loginShellPATH(supervisor: sup ?? .appDefault()) }
    }

    func launcher(_ e: EngineID) -> URL { layout.binDir.appendingPathComponent(e.rawValue) }
    func link(_ e: EngineID) -> URL { binDir.appendingPathComponent(e.rawValue) }

    public var pathLine: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let shown = binDir.path.hasPrefix(home + "/") ? "$HOME" + binDir.path.dropFirst(home.count) : binDir.path
        return "export PATH=\"\(shown):$PATH\""
    }

    public func status() async -> TerminalLinkStatus {
        var linked: [EngineID] = []
        var conflicts: [EngineID: String] = [:]
        for e in EngineID.installable {
            switch state(e) {
            case .ours: linked.append(e)
            case .absent: break
            case .taken(let what): conflicts[e] = what
            }
        }
        var onPath: Bool?
        if let path = await pathProvider() {
            let target = binDir.standardizedFileURL.path
            onPath = path.split(separator: ":").contains { URL(fileURLWithPath: String($0)).standardizedFileURL.path == target }
        }
        return TerminalLinkStatus(binDir: binDir, linked: linked, conflicts: conflicts, binDirOnPATH: onPath, pathLine: pathLine)
    }

    enum LinkState: Equatable { case absent, ours, taken(String) }

    func state(_ e: EngineID) -> LinkState {
        let path = link(e).path
        var st = stat()
        guard lstat(path, &st) == 0 else { return .absent }
        if (st.st_mode & S_IFMT) == S_IFLNK,
           let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: path),
           URL(fileURLWithPath: dest).standardizedFileURL.path == launcher(e).standardizedFileURL.path {
            return .ours
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            let dest = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? "?"
            return .taken("a link to \(dest)")
        }
        return .taken("a file")
    }

    /// Writes the launchers and links every installed engine that isn't
    /// taken. Returns the status afterwards.
    @discardableResult
    public func makeAvailable() async throws -> TerminalLinkStatus {
        let fm = FileManager.default
        try fm.createDirectory(at: layout.binDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        for e in EngineID.installable {
            try writeLauncher(e)
            if state(e) == .absent {
                try fm.createSymbolicLink(atPath: link(e).path, withDestinationPath: launcher(e).path)
            }
        }
        return await status()
    }

    /// Removes only links that point at mlx-bar's launchers.
    @discardableResult
    public func remove() async -> TerminalLinkStatus {
        for e in EngineID.installable where state(e) == .ours {
            try? FileManager.default.removeItem(atPath: link(e).path)
        }
        return await status()
    }

    func writeLauncher(_ e: EngineID) throws {
        let root = layout.root(e).path
        let script = """
        #!/bin/sh
        # mlx-bar's launcher for \(e.displayName): runs the version mlx-bar installed.
        # Written by mlx-bar ("Make available in Terminal"); safe to delete.
        root=\(Self.shellQuote(root))
        version="$(cat "$root/current" 2>/dev/null)"
        if [ -z "$version" ] || [ ! -x "$root/$version/bin/\(e.rawValue)" ]; then
          echo "\(e.rawValue): not installed by mlx-bar; open mlx-bar → Settings → Engines" >&2
          exit 127
        fi
        exec "$root/$version/bin/\(e.rawValue)" "$@"

        """
        let url = launcher(e)
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The PATH a new Terminal window gets, from the user's login shell.
    public static func loginShellPATH(supervisor: Supervisor) async -> String? {
        let shell = getpwuid(getuid()).flatMap { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
        let marker = "MLXBAR-PATH="
        let cmd = SupervisedCommand(
            executable: URL(fileURLWithPath: shell), arguments: ["-l", "-c", "printf '\(marker)%s\\n' \"$PATH\""],
            environment: EngineEnvironment.base(ProcessInfo.processInfo.environment),
            timeLimit: 10, label: "read the login shell's PATH")
        guard let result = try? await supervisor.run(cmd), result.exit.succeeded,
              let line = result.tail.last(where: { $0.hasPrefix(marker) }) else { return nil }
        return String(line.dropFirst(marker.count))
    }
}
