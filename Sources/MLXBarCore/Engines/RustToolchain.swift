// SPDX-License-Identifier: Apache-2.0
//
// The private Rust toolchain for the source-build fallback (research §5,
// fallback 2; notes/installer.md §2–3).
//
// Only fetched when a package's ready-made binary won't load on macOS 27 and
// the lock lists no alternate. Nothing in either engine's lock needed it on
// this Mac (2026-11-15). It installs into engines/toolchains/rust with
// rustup's minimal profile and a pinned toolchain: Rust 1.98 fixed the
// misaligned string tables, and 1.99.0 was tested good (block/buzz#8074).
// Homebrew's Rust is never used: its 1.98.1 still produced broken binaries.

import CryptoKit
import Foundation

public enum RustToolchain {
    public static let toolchain = "1.99.0"
    /// rustup-init pinned to an exact version, checked against a checksum
    /// committed here, not one fetched from the same server as the binary
    /// (commit security review, 2026-11-15). rustup 1.29.3, checked
    /// 2026-11-15 against the release's own .sha256.
    static let rustupVersion = "1.29.3"
    static let rustupInit = URL(string: "https://static.rust-lang.org/rustup/archive/\(rustupVersion)/aarch64-apple-darwin/rustup-init")!
    static let rustupInitSHA256 = "63752a1919a3a4793173ec70f8f212621a7ce38ba6a246095984482f4de20f9f"

    /// The environment a source build needs, fetching the toolchain first if
    /// it isn't there.
    public static let ensure: @Sendable (EngineLayout, Supervisor) async throws -> [String: String] = { layout, supervisor in
        let rustup = layout.rustDir.appendingPathComponent("rustup")
        let cargo = layout.rustDir.appendingPathComponent("cargo")
        let env: [String: String] = [
            "RUSTUP_HOME": rustup.path,
            "CARGO_HOME": cargo.path,
            "RUSTUP_TOOLCHAIN": toolchain,
            // Rust's toolchain first, then Apple's linker; never Homebrew.
            "PATH": cargo.appendingPathComponent("bin").path + ":/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        if FileManager.default.isExecutableFile(atPath: cargo.appendingPathComponent("bin/cargo").path) { return env }

        try FileManager.default.createDirectory(at: layout.rustDir, withIntermediateDirectories: true)
        let (binary, _) = try await URLSession.shared.data(from: rustupInit)
        guard sha256Hex(binary) == rustupInitSHA256 else {
            throw EngineInstallError.commandFailed(step: "fetching Rust", detail: "rustup-init's checksum didn't match", package: nil)
        }
        let initURL = layout.rustDir.appendingPathComponent("rustup-init")
        try binary.write(to: initURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: initURL.path)
        var installEnv = EngineEnvironment.base(ProcessInfo.processInfo.environment)
        for (k, v) in env { installEnv[k] = v }
        let result = try await supervisor.run(SupervisedCommand(
            executable: initURL,
            arguments: ["-y", "--no-modify-path", "--profile", "minimal", "--default-toolchain", toolchain],
            environment: installEnv, timeLimit: 900, label: "install Rust \(toolchain) for a source build"))
        try? FileManager.default.removeItem(at: initURL)
        guard result.exit.succeeded else {
            throw EngineInstallError.commandFailed(step: "installing Rust", detail: result.tail.last ?? result.exit.description, package: nil)
        }
        return env
    }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
