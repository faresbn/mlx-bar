// SPDX-License-Identifier: Apache-2.0
//
// Checking an installed engine by loading it (plan §3, "Verify by loading").
//
//   optiq: `optiq --version` reports the locked version; `optiq serve --help`
//          lists every flag of OptiqServeFlags.optiqOwn, and
//          `mlx_lm.server --help` the ones optiq forwards (R30).
//   oMLX:  `omlx --version` reports the locked version, and
//          `native_kernel_status()` reports every kernel available. The
//          kernel names aren't hard-coded; they changed in 0.7.1
//          (notes/engines-2026-11.md §2).
//   Both:  the lock's import list loads in the environment's Python, and no
//          binary in it breaks macOS 27's alignment rule (MachOAlignment).
//
// Every command runs under the supervising helper with a time limit, in the
// engine's own environment (EngineEnvironment.engine), so the check is the
// same as a real start, and can't write to ~/.optiq or ~/.omlx.

import Foundation

public struct EngineCheck: Sendable, Equatable {
    public var name: String
    public var passed: Bool
    public var detail: String
}

public struct EngineVerification: Sendable, Equatable {
    public var engine: EngineID
    public var version: String
    public var checks: [EngineCheck]
    /// Binaries whose string table breaks the alignment rule macOS 27's
    /// loader was reported to enforce, relative to the environment. Reported
    /// only: on macOS 27.2 such files still load (2026-11-15), so the loader
    /// itself is the judge, below.
    public var misalignedBinaries: [String]
    /// Of those, the libraries that really fail to load.
    public var unloadableBinaries: [String] = []
    /// Packages that hold a binary that failed, best known.
    public var failingPackages: [String]

    public var passed: Bool { checks.allSatisfy(\.passed) && unloadableBinaries.isEmpty }

    /// One line for Settings.
    public var summary: String {
        if passed { return "\(engine.displayName) \(version) loads and every check passed" }
        var parts = checks.filter { !$0.passed }.map { "\($0.name): \($0.detail)" }
        if !unloadableBinaries.isEmpty {
            parts.append("\(unloadableBinaries.count) binary file(s) macOS won't load: \(unloadableBinaries.joined(separator: ", "))")
        }
        if !failingPackages.isEmpty { parts.append("failing package: \(failingPackages.joined(separator: ", "))") }
        return parts.joined(separator: "; ")
    }
}

extension EngineID {
    public var displayName: String {
        switch self {
        case .optiq: return "optiq"
        case .omlx: return "oMLX"
        case .apple: return "Apple's model"
        }
    }
}

public struct EngineVerifier: Sendable {
    public let supervisor: Supervisor
    public let layout: EngineLayout
    /// Seconds each check may take. Importing transformers is the slow part.
    public var timeLimit: Int = 180
    public var inherited: [String: String] = ProcessInfo.processInfo.environment

    public init(supervisor: Supervisor, layout: EngineLayout) {
        self.supervisor = supervisor
        self.layout = layout
    }

    public static let kernelMarker = "MLXBAR-KERNELS "
    public static let unloadableMarker = "MLXBAR-UNLOADABLE "

    public func verify(_ lock: EngineLock, folder: URL, logFile: URL? = nil) async -> EngineVerification {
        let engine = lock.engine
        try? FileManager.default.createDirectory(at: layout.home(engine).appendingPathComponent("tmp"), withIntermediateDirectories: true)
        let bin = folder.appendingPathComponent("bin")
        let python = bin.appendingPathComponent("python")
        var checks: [EngineCheck] = []
        var failing: [String] = []

        // 1. The version.
        let entry = bin.appendingPathComponent(lock.executable)
        let version = await run(entry, ["--version"], engine, logFile)
        let versionOK = version.ok && version.text.contains(lock.version)
        checks.append(EngineCheck(
            name: "\(lock.executable) --version", passed: versionOK,
            detail: versionOK ? lock.version : Self.lastLines(version.text, or: version.exit)))
        if !version.ok { failing += Self.packagesInLoadErrors(version.text, environment: folder) }

        // 2. Engine-specific.
        switch engine {
        case .optiq:
            let help = await run(entry, ["serve", "--help"], engine, logFile)
            let missingOwn = help.ok ? OptiqServeFlags.missing(OptiqServeFlags.optiqOwn, in: help.text) : OptiqServeFlags.optiqOwn
            checks.append(EngineCheck(
                name: "optiq serve --help", passed: help.ok && missingOwn.isEmpty,
                detail: !help.ok ? Self.lastLines(help.text, or: help.exit)
                    : missingOwn.isEmpty ? "every flag mlx-bar passes is there" : "missing \(missingOwn.joined(separator: ", "))"))
            let mlxHelp = await run(python, ["-m", "mlx_lm.server", "--help"], engine, logFile)
            let missingFwd = mlxHelp.ok ? OptiqServeFlags.missing(OptiqServeFlags.forwardedToMLXLM, in: mlxHelp.text) : OptiqServeFlags.forwardedToMLXLM
            checks.append(EngineCheck(
                name: "mlx_lm.server --help", passed: mlxHelp.ok && missingFwd.isEmpty,
                detail: !mlxHelp.ok ? Self.lastLines(mlxHelp.text, or: mlxHelp.exit)
                    : missingFwd.isEmpty ? "--model, --host and --port are there" : "missing \(missingFwd.joined(separator: ", "))"))
        case .omlx:
            let script = "import json; from omlx.custom_kernels import native_kernel_status as s; print(\(Self.pyString(Self.kernelMarker)) + json.dumps(s()))"
            let kernels = await run(python, ["-c", script], engine, logFile)
            let (ok, detail) = Self.judgeKernels(kernels)
            checks.append(EngineCheck(name: "native_kernel_status()", passed: ok, detail: detail))
            if !kernels.ok { failing += Self.packagesInLoadErrors(kernels.text, environment: folder) }
        case .apple:
            break
        }

        // 3. Imports.
        if !lock.verifyImports.isEmpty {
            let imports = await run(python, ["-c", "import " + lock.verifyImports.joined(separator: ", ")], engine, logFile)
            checks.append(EngineCheck(
                name: "import \(lock.verifyImports.joined(separator: ", "))", passed: imports.ok,
                detail: imports.ok ? "loaded" : Self.lastLines(imports.text, or: imports.exit)))
            if !imports.ok { failing += Self.packagesInLoadErrors(imports.text, environment: folder) }
        }

        // 4. Every binary. The static check finds candidates; each candidate
        // library is then loaded for real, and only a refusal counts.
        let misaligned = MachOAlignment.misaligned(under: folder)
        let libraries = misaligned.filter { $0.hasSuffix(".so") || $0.hasSuffix(".dylib") }
        var unloadable: [String] = []
        if !libraries.isEmpty {
            let paths = libraries.map { Self.pyString(folder.appendingPathComponent($0).path) }.joined(separator: ", ")
            let script = "import ctypes\nfor p in [\(paths)]:\n    try: ctypes.CDLL(p)\n    except OSError as e: print(\(Self.pyString(Self.unloadableMarker)) + p)"
            let load = await run(python, ["-c", script], engine, logFile)
            let base = folder.standardizedFileURL.path + "/"
            unloadable = load.text.split(separator: "\n").filter { $0.hasPrefix(Self.unloadableMarker) }
                .map { String($0.dropFirst(Self.unloadableMarker.count)).replacingOccurrences(of: base, with: "") }
            if !load.ok { unloadable = libraries }
        }
        let owners = MachOAlignment.owningPackages(of: unloadable, environment: folder)
        failing += unloadable.compactMap { owners[$0] }

        var seen = Set<String>()
        var result = EngineVerification(
            engine: engine, version: lock.version, checks: checks,
            misalignedBinaries: misaligned, failingPackages: failing.filter { seen.insert($0).inserted })
        result.unloadableBinaries = unloadable
        return result
    }

    // MARK: -

    struct Output { var exit: SupervisedExit; var text: String; var ok: Bool { exit.succeeded } }

    func run(_ exe: URL, _ args: [String], _ engine: EngineID, _ log: URL?) async -> Output {
        let command = SupervisedCommand(
            executable: exe, arguments: args,
            environment: EngineEnvironment.engine(engine, layout: layout, inherited: inherited),
            workingDirectory: EngineEnvironment.workingDirectory(engine, layout: layout),
            timeLimit: timeLimit, label: "check \(engine.rawValue): \(exe.lastPathComponent) \(args.first ?? "")",
            engine: nil, logFile: log)
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            return Output(exit: .spawnFailed, text: "\(exe.lastPathComponent) is missing from the environment")
        }
        do {
            let result = try await supervisor.run(command)
            return Output(exit: result.exit, text: result.tail.joined(separator: "\n"))
        } catch {
            return Output(exit: .helperFailed, text: String(describing: error))
        }
    }

    static func judgeKernels(_ out: Output) -> (Bool, String) {
        guard out.ok, let line = out.text.split(separator: "\n").last(where: { $0.hasPrefix(kernelMarker) }),
              let data = line.dropFirst(kernelMarker.count).data(using: .utf8),
              let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !status.isEmpty else {
            return (false, out.ok ? "no kernel report" : lastLines(out.text, or: out.exit))
        }
        var unavailable: [String] = []
        for (name, value) in status.sorted(by: { $0.key < $1.key }) {
            let entry = value as? [String: Any]
            if entry?["available"] as? Bool != true {
                let why = (entry?["import_error"] as? String).map { " (\($0))" } ?? ""
                unavailable.append(name + why)
            }
        }
        if unavailable.isEmpty {
            return (true, "\(status.count) kernels available: \(status.keys.sorted().joined(separator: ", "))")
        }
        return (false, "unavailable: \(unavailable.joined(separator: "; "))")
    }

    /// Packages named by a loader error: "dlopen(<path>/site-packages/x/_y.so"
    /// or "mis-aligned LINKEDIT string pool" on a file.
    static func packagesInLoadErrors(_ text: String, environment: URL) -> [String] {
        var files: [String] = []
        let base = environment.standardizedFileURL.path + "/"
        for line in text.split(separator: "\n") {
            guard let r = line.range(of: "dlopen(") else { continue }
            let rest = line[r.upperBound...]
            let path = String(rest.prefix { $0 != "," && $0 != ")" })
            if path.hasPrefix(base) { files.append(String(path.dropFirst(base.count))) }
        }
        let owners = MachOAlignment.owningPackages(of: files, environment: environment)
        return files.compactMap { owners[$0] }
    }

    static func lastLines(_ text: String, or exit: SupervisedExit) -> String {
        let lines = text.split(separator: "\n").suffix(3).joined(separator: " / ")
        return lines.isEmpty ? exit.description : lines
    }

    static func pyString(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}
