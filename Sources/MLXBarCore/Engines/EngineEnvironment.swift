// SPDX-License-Identifier: Apache-2.0
//
// The exact environments mlx-bar gives uv and the engines.
//
// Nothing is inherited from mlx-bar's own environment except HOME, the
// language and the user's temporary folder. A variable in Fares's shell or
// login session can't change what uv installs or how an engine behaves.
//
// uv (notes/installer.md §1, "Confining uv to one folder"): its cache, its
// Python, its tool and credential folders and every XDG location point inside
// engines/, it reads no `uv.toml` or `pyproject.toml` (UV_NO_CONFIG,
// UV_NO_SYSTEM_CONFIG), and it only ever uses its own Python. PATH holds only
// /bin and /usr/sbin, so an install can't depend on git or on anything
// Homebrew installed. The XDG overrides are set for uv only, never for an
// engine: Hugging Face's library honours XDG_CACHE_HOME too, and where models
// live is mlx-bar's decision (notes/installer.md, "Cautions").
//
// optiq: OPTIQ_HOME inside engines/optiq/, every inherited OPTIQ_* dropped
// (none are inherited anyway), started from that folder so no repo-level
// `.optiq/config.yaml` applies (notes/engines-2026-11.md §1).
// oMLX: OMLX_BASE_PATH inside engines/omlx/, never ~/.omlx (research §4).

import Foundation

public enum EngineEnvironment {
    /// What every child gets from mlx-bar's own environment.
    static func base(_ inherited: [String: String]) -> [String: String] {
        var env: [String: String] = [:]
        env["HOME"] = inherited["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        env["LANG"] = inherited["LANG"] ?? "en_US.UTF-8"
        if let lc = inherited["LC_ALL"] { env["LC_ALL"] = lc }
        env["NO_COLOR"] = "1"
        return env
    }

    public static let installPATH = "/bin:/usr/sbin:/sbin"

    /// For every uv call. `downloadPython` is false for repairs that must not
    /// fetch a different interpreter.
    public static func uv(
        layout: EngineLayout,
        downloadPython: Bool = true,
        inherited: [String: String] = ProcessInfo.processInfo.environment,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var env = base(inherited)
        let home = layout.uvHomeDir.path
        env["PATH"] = installPATH
        env["UV_CACHE_DIR"] = layout.uvCacheDir.path
        env["UV_PYTHON_INSTALL_DIR"] = layout.pythonDir.path
        env["UV_PYTHON_CACHE_DIR"] = layout.cacheDir.appendingPathComponent("python-downloads").path
        env["UV_PYTHON_BIN_DIR"] = layout.pythonDir.appendingPathComponent("bin").path
        env["UV_PYTHON_INSTALL_BIN"] = "0"
        env["UV_TOOL_DIR"] = home + "/tools"
        env["UV_TOOL_BIN_DIR"] = home + "/tools/bin"
        env["UV_CREDENTIALS_DIR"] = home + "/credentials"
        env["UV_NO_CONFIG"] = "1"
        env["UV_NO_SYSTEM_CONFIG"] = "1"
        env["UV_MANAGED_PYTHON"] = "1"
        env["UV_NO_MODIFY_PATH"] = "1"
        env["UV_LINK_MODE"] = "clone"
        env["UV_PYTHON_DOWNLOADS"] = downloadPython ? "automatic" : "never"
        env["XDG_CACHE_HOME"] = home + "/xdg/cache"
        env["XDG_DATA_HOME"] = home + "/xdg/data"
        env["XDG_CONFIG_HOME"] = home + "/xdg/config"
        env["XDG_BIN_HOME"] = home + "/xdg/bin"
        env["TMPDIR"] = layout.cacheDir.appendingPathComponent("tmp").path + "/"
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// For running an installed engine's commands: the verification checks
    /// now, and (M3, M5) the engines themselves, which add their key and
    /// ports on top.
    public static func engine(
        _ engine: EngineID,
        layout: EngineLayout,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = base(inherited)
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        // Inside mlx-bar's folder, so nothing an engine writes lands outside it.
        env["TMPDIR"] = layout.home(engine).appendingPathComponent("tmp").path + "/"
        env["PYTHONNOUSERSITE"] = "1"
        switch engine {
        case .optiq:
            env["OPTIQ_HOME"] = layout.home(.optiq).path
        case .omlx:
            env["OMLX_BASE_PATH"] = layout.home(.omlx).path
        case .apple:
            break
        }
        return env
    }

    /// The folder an engine's commands start in: its home, so nothing reads
    /// configuration from wherever mlx-bar was launched.
    public static func workingDirectory(_ engine: EngineID, layout: EngineLayout) -> URL {
        layout.home(engine)
    }
}
