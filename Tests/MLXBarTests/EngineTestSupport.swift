// SPDX-License-Identifier: Apache-2.0
//
// Shared by the engine and supervision tests: the helper binary, a stand-in
// for mlx-bar that a test can kill, temporary folders, and a fake uv with
// fake engines (tiny shell scripts), so nothing here installs a real engine
// (plan §11, R29).

import Darwin
import Foundation
import XCTest
@testable import MLXBarCore

enum EngineTestSupport {
    /// The MLXBar executable built beside the test bundle. It is the helper.
    static var helperExecutable: URL {
        let products = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
        return products.appendingPathComponent("MLXBar")
    }
    final class Marker {}

    /// A new empty folder under the test TMPDIR. `spaced` puts a space in its
    /// name, as "Application Support" has.
    /// Scripts/test.sh's TMPDIR, inside the repo's scratch folder (TestTemp).
    static var scratch: URL { TestTemp.dir }

    static func tempDir(_ name: String = "t", spaced: Bool = true) throws -> URL {
        let dir = scratch
            .appendingPathComponent("\(name)\(spaced ? " dir" : "")-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.standardizedFileURL
    }

    /// The repo's mlx-bar folder.
    static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: - A killable stand-in for mlx-bar

    final class StandIn {
        let process = Process()
        var identity: ProcessIdentity!

        init() throws {
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["600"]
            try process.run()
            for _ in 0..<100 {
                if let id = ProcessIdentity.of(pid: process.processIdentifier) { identity = id; return }
                usleep(10_000)
            }
            XCTFail("stand-in didn't start")
        }

        private var killed = false

        func kill() {
            guard !killed else { return }
            killed = true
            Darwin.kill(process.processIdentifier, SIGKILL)
            XCTAssertTrue(EngineTestSupport.waitExited(process), "the stand-in didn't exit after SIGKILL")
        }

        deinit { if process.isRunning { kill() } }
    }

    /// Waits for a Foundation `Process` to exit, up to `timeout`, without
    /// `waitUntilExit()`. That call waits in the current thread's run loop
    /// for Foundation's exit notice, with no time limit, and twice (found
    /// 2026-11-16) the notice never arrived during an async test: both runs
    /// sat in `StandIn.kill()` for hours. Polling `isRunning` has a limit;
    /// if Foundation still hasn't seen the exit by then, the process is
    /// reaped here, so a test can fail but never hang.
    @discardableResult
    static func waitExited(_ p: Process, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline { usleep(10_000) }
        guard p.isRunning else { return true }
        var status: Int32 = 0
        let r = waitpid(p.processIdentifier, &status, WNOHANG)
        // Reaped here, or already reaped by Foundation (ECHILD).
        return r == p.processIdentifier || (r == -1 && errno == ECHILD)
    }

    // MARK: - Processes by marker

    /// pids whose command line contains `token`.
    static func pids(matching token: String) -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", token]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        waitExited(p)
        return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
    }

    /// Waits until no process matches, up to `timeout`.
    static func waitGone(_ token: String, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if pids(matching: token).isEmpty { return true }
            usleep(100_000)
        }
        return pids(matching: token).isEmpty
    }

    static func waitFor(_ timeout: TimeInterval = 20, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(50_000)
        }
        return condition()
    }

    static func uniqueSleep() -> String {
        // A sleep length no other process uses, to find it again by pgrep.
        "9\(Int.random(in: 100_000...999_999))"
    }

    static func writeScript(_ url: URL, _ body: String) throws {
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

// MARK: - The fake uv and fake engines

/// A self-contained world for EngineManager: a data folder (with a space in
/// its name), an assets folder holding a fake uv, a locks folder, and a
/// control folder the fake scripts read to misbehave on cue.
struct FakeEngineWorld {
    let root: URL
    let data: URL
    let assets: URL
    let locks: URL
    let control: URL
    let layout: EngineLayout
    let logs: URL
    let runDir: URL

    init() throws {
        root = try EngineTestSupport.tempDir("engines")
        data = root.appendingPathComponent("mlx bar data", isDirectory: true)
        assets = root.appendingPathComponent("assets", isDirectory: true)
        locks = root.appendingPathComponent("locks", isDirectory: true)
        control = root.appendingPathComponent("control", isDirectory: true)
        logs = data.appendingPathComponent("logs", isDirectory: true)
        runDir = data.appendingPathComponent("run", isDirectory: true)
        for d in [data, assets, locks, control, logs, runDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        layout = EngineLayout(enginesDir: data.appendingPathComponent("engines", isDirectory: true))
        try writeFakeUV()
        try FileManager.default.createDirectory(at: assets.appendingPathComponent("omlx-0.7.3"), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: assets.appendingPathComponent("omlx-0.7.3/omlx-0.7.3-fake.whl").path, contents: Data("fake".utf8))
    }

    func set(_ flag: String, _ content: String = "") {
        FileManager.default.createFile(atPath: control.appendingPathComponent(flag).path, contents: Data(content.utf8))
    }
    func clear(_ flag: String) { try? FileManager.default.removeItem(at: control.appendingPathComponent(flag)) }
    func exists(_ flag: String) -> Bool { FileManager.default.fileExists(atPath: control.appendingPathComponent(flag).path) }
    func read(_ flag: String) -> String { (try? String(contentsOf: control.appendingPathComponent(flag), encoding: .utf8)) ?? "" }

    /// A minimal lock in the real format.
    @discardableResult
    func addLock(_ engine: EngineID, _ version: String, estimate: Int64 = 1000, alternate: String? = nil) throws -> URL {
        let hash = String(repeating: "a", count: 64)
        var text = """
        # mlx-bar-engine: \(engine.rawValue)
        # mlx-bar-version: \(version)
        # mlx-bar-python: 3.13.16
        # mlx-bar-executable: \(engine.rawValue)
        # mlx-bar-disk-estimate-bytes: \(estimate)
        # mlx-bar-verify-imports: mlx.core \(engine.rawValue)

        """
        if let alternate { text += "# mlx-bar-alternate: \(alternate)\n" }
        switch engine {
        case .optiq:
            text += "mlx-optiq==\(version) \\\n    --hash=sha256:\(hash)\n    # via -r optiq-req.txt\n"
            text += "fakepkg==1.0 \\\n    --hash=sha256:\(hash)\n"
        default:
            text += "omlx @ file://{MLXBAR_ENGINE_ASSETS}/omlx-0.7.3/omlx-0.7.3-fake.whl \\\n    --hash=sha256:\(hash)\n"
            text += "fakepkg==1.0 \\\n    --hash=sha256:\(hash)\n"
        }
        let url = locks.appendingPathComponent("\(engine.rawValue)-\(version).lock.txt")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    var catalog: EngineCatalog { EngineCatalog(lockDirs: [locks], assetsDir: assets) }

    func supervisor(parent: ProcessIdentity = .current) -> Supervisor {
        Supervisor(helperExecutable: EngineTestSupport.helperExecutable, runDir: runDir, parent: parent)
    }

    func manager(
        parent: ProcessIdentity = .current,
        mode: EngineInstallMode = .sequential,
        runtime: EngineRuntimeControl = NoEngineRuntime(),
        freeSpace: Int64? = nil,
        clt: Bool = false,
        catalog: EngineCatalog? = nil
    ) -> EngineManager {
        let tools = CommandLineTools(isInstalled: { _ in clt }, requestInstall: { _ in })
        let options = EngineManagerOptions(
            freeSpace: { _ in freeSpace ?? 1_000_000_000_000 },
            installMode: mode, logsDir: logs, commandLineTools: tools,
            rustToolchain: { _, _ in ["PATH": "/usr/bin:/bin"] },
            verifyTimeLimit: 20, syncTimeLimit: 120)
        return EngineManager(layout: layout, catalog: catalog ?? self.catalog,
                             supervisor: supervisor(parent: parent), runtime: runtime, options: options)
    }

    /// uv's stand-in. Records each call and its environment, creates the
    /// folders uv would, and writes fake engines that answer the checks.
    private func writeFakeUV() throws {
        let c = control.path
        let uv = """
        #!/bin/bash
        CTRL='\(c)'
        # mlx-bar gives uv a PATH without /usr/bin; the fake itself needs it.
        GIVEN_PATH="$PATH"
        export PATH=/usr/bin:/bin
        n=$(ls "$CTRL" | grep -c '^call-' )
        echo "$@" > "$CTRL/call-$n.args"
        PATH="$GIVEN_PATH" /usr/bin/env > "$CTRL/call-$n.env"
        case "$1 $2" in
          "python install")
            v="$3"
            mkdir -p "$UV_PYTHON_INSTALL_DIR/cpython-$v-macos-aarch64-none/bin"
            printf '#!/bin/sh\\nexit 0\\n' > "$UV_PYTHON_INSTALL_DIR/cpython-$v-macos-aarch64-none/bin/python3"
            chmod +x "$UV_PYTHON_INSTALL_DIR/cpython-$v-macos-aarch64-none/bin/python3"
            echo "Downloading cpython-$v-macos-aarch64-none (download) (24.1MiB)"
            echo " Downloaded cpython-$v-macos-aarch64-none (download)"
            echo "Installed Python $v in 1.2s"
            exit 0 ;;
          "cache clean") exit 0 ;;
        esac
        if [ "$1" = "venv" ]; then
          dir="${@: -1}"
          mkdir -p "$dir/bin" "$dir/lib/python3.13/site-packages"
          cp "$CTRL/../fake-python" "$dir/bin/python"
          echo "Creating virtual environment at: $dir"
          exit 0
        fi
        if [ "$1 $2" = "pip sync" ]; then
          req="${@: -1}"
          py="$4"
          dir="$(dirname "$(dirname "$py")")"
          base="$(basename "$req" .requirements.txt)"
          engine="${base%%-*}"; version="${base#*-}"
          if [ -f "$CTRL/sync-sleep" ]; then
            touch "$CTRL/sync-started"
            sleep $(cat "$CTRL/sync-sleep") &
            wait
            exit 1
          fi
          echo "Resolved 3 packages in 0.10s"
          if [ -f "$CTRL/sync-fail" ]; then
            echo "error: Failed to download \\`mlx-metal==0.32.4\\`"
            echo "  Caused by: Request failed after 3 retries"
            exit 2
          fi
          echo "Downloading mlx-metal (64.5MiB)"
          echo "Downloading transformers (10.6MiB)"
          echo " Downloaded transformers"
          echo " Downloaded mlx-metal"
          echo "Prepared 3 packages in 1.01s"
          echo "Installed 3 packages in 12ms"
          echo " + fakepkg==1.0"
          echo " + mlx==0.32.4"
          echo " + mlx-optiq==$version"
          sed "s/@VERSION@/$version/g" "$CTRL/../fake-$engine" > "$dir/bin/$engine"
          chmod +x "$dir/bin/$engine"
          mkdir -p "$dir/lib/python3.13/site-packages/fakepkg-1.0.dist-info"
          echo "fakepkg/_native.so,," > "$dir/lib/python3.13/site-packages/fakepkg-1.0.dist-info/RECORD"
          echo "$version" > "$dir/installed-version"
          exit 0
        fi
        if [ "$1 $2" = "pip install" ]; then
          echo "$@" >> "$CTRL/pip-install.log"
          [ -f "$CTRL/fix-on-install" ] && rm -f "$CTRL/import-fail"
          echo "Installed 1 package in 3ms"
          exit 0
        fi
        echo "fake uv: unexpected $*" >&2
        exit 9
        """
        try EngineTestSupport.writeScript(assets.appendingPathComponent("uv"), uv)

        let python = """
        #!/bin/bash
        CTRL='\(c)'
        here="$(cd "$(dirname "$0")/.." && pwd)"
        if [ "$1" = "-m" ] && [ "$2" = "mlx_lm.server" ]; then
          echo "usage: mlx_lm.server [--model MODEL] [--host HOST] [--port PORT]"; exit 0
        fi
        if [ "$1" = "-c" ]; then
          case "$2" in
            *native_kernel_status*)
              if [ -f "$CTRL/kernel-missing" ]; then
                echo 'MLXBAR-KERNELS {"attention": {"available": true, "import_error": null}, "lowbit": {"available": false, "import_error": "no Metal"}}'
              else
                echo 'MLXBAR-KERNELS {"attention": {"available": true, "import_error": null}, "lowbit": {"available": true, "import_error": null}}'
              fi
              exit 0 ;;
            import*)
              if [ -f "$CTRL/import-fail" ]; then
                echo "ImportError: dlopen($here/lib/python3.13/site-packages/fakepkg/_native.so, 0x0002): mis-aligned LINKEDIT string pool"
                exit 1
              fi
              exit 0 ;;
          esac
        fi
        exit 0
        """
        try EngineTestSupport.writeScript(control.deletingLastPathComponent().appendingPathComponent("fake-python"), python)

        let optiq = """
        #!/bin/bash
        CTRL='\(c)'
        if [ "$1" = "--version" ]; then echo "mlx-optiq, version @VERSION@"; exit 0; fi
        if [ "$1 $2" = "serve --help" ]; then
          echo "Usage: optiq serve [OPTIONS]"
          for f in \(OptiqServeFlags.optiqOwn.joined(separator: " ")); do
            grep -qx -- "$f" "$CTRL/optiq-drop-flags" 2>/dev/null || echo "  $f"
          done
          exit 0
        fi
        if [ "$1" = "serve" ]; then
          echo "$$ @VERSION@" >> "$CTRL/served"
          exec sleep 600
        fi
        exit 0
        """
        try EngineTestSupport.writeScript(control.deletingLastPathComponent().appendingPathComponent("fake-optiq"), optiq)

        let omlx = """
        #!/bin/bash
        if [ "$1" = "--version" ]; then echo "@VERSION@"; exit 0; fi
        exit 0
        """
        try EngineTestSupport.writeScript(control.deletingLastPathComponent().appendingPathComponent("fake-omlx"), omlx)
    }
}

/// Stands in for M3's engine runner: records the order of calls and runs a
/// fake engine under the helper from whatever `current` names.
actor FakeRuntime: EngineRuntimeControl {
    let layout: EngineLayout
    let supervisor: Supervisor
    private(set) var calls: [String] = []
    private var running: SupervisedProcess?
    private(set) var runningFolder: String?

    init(layout: EngineLayout, supervisor: Supervisor) {
        self.layout = layout
        self.supervisor = supervisor
    }

    func start() throws {
        guard let folder = layout.currentFolderName(.optiq), let exe = layout.currentExecutable(.optiq) else { return }
        let record = layout.currentRecord(.optiq)
        running = try supervisor.start(SupervisedCommand(
            executable: exe, arguments: ["serve"], environment: ["PATH": "/usr/bin:/bin"],
            label: "engine optiq", engine: .optiq, engineVersion: record?.version))
        runningFolder = folder
        calls.append("start \(folder)")
    }

    nonisolated func drainAndStop(_ engine: EngineID) async -> Bool { await drain(engine) }

    private func drain(_ engine: EngineID) async -> Bool {
        calls.append("drain \(engine.rawValue) \(runningFolder ?? "-")")
        guard let p = running else { return false }
        p.stop()
        _ = await p.waitForExit()
        running = nil
        calls.append("stopped")
        return true
    }

    nonisolated func resume(_ engine: EngineID, wasRunning: Bool) async { await doResume(engine, wasRunning) }

    private func doResume(_ engine: EngineID, _ wasRunning: Bool) async {
        calls.append("resume \(engine.rawValue) \(wasRunning)")
        if wasRunning { try? start() }
    }

    func stopAll() async {
        running?.stop()
        if let p = running { _ = await p.waitForExit() }
        running = nil
    }
}
