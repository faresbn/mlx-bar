// SPDX-License-Identifier: Apache-2.0
//
// The per-launch key each engine is started with.
//
// Replaces OptiQ Bar's client API key. Clients no longer need one: they talk
// to mlx-bar's front door, which is this Mac only. The engines listen on
// private ports, and each gets a key mlx-bar generates at launch, so another
// app or a misconfigured client can't call an engine directly and skip the
// memory gate.
//
// optiq 0.8.2 requires the exact key once one is set (`optiq/auth.py`,
// `check()`, hmac compare), and so does oMLX 0.7.3 (`server.py:393–414`).
//
// The key travels in the engine's environment (`OPTIQ_API_KEY`,
// `OMLX_API_KEY`), never on its command line, where a process listing would
// show it. It's never written to disk and never logged (plan §11, R2).

import Foundation
import Security

public struct EngineKey: Sendable, Equatable, CustomStringConvertible {
    public let value: String

    public init(value: String) { self.value = value }

    /// 24 random bytes from the system's CSPRNG, as hex.
    public static func generate() -> EngineKey {
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "the system random generator failed")
        return EngineKey(value: "sk-mlxbar-" + bytes.map { String(format: "%02x", $0) }.joined())
    }

    /// Never the value, so a key can't leak through string interpolation into
    /// a log or a diagnostics report.
    public var description: String { "set" }
}
