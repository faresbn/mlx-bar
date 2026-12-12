// SPDX-License-Identifier: Apache-2.0
//
// The engines mlx-bar runs. Shared by the engine manager (M1), the registry's
// engine bindings (M2), the gate and the front door (M3 onward).

public enum EngineID: String, Codable, Sendable, CaseIterable, Hashable {
    /// `optiq serve`, one model per process.
    case optiq
    /// oMLX, several models in one process, plus embeddings.
    case omlx
    /// Apple's on-device Foundation Models, in mlx-bar's own process (M4).
    case apple

    /// The engines mlx-bar installs into `engines/`. Apple's model ships with
    /// macOS.
    public static let installable: [EngineID] = [.optiq, .omlx]
}
