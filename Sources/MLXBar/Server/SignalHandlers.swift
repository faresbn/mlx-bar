// SPDX-License-Identifier: Apache-2.0
//
// Derived from oMLX (https://github.com/jundot/omlx), Apache-2.0,
//   apps/omlx-mac/Sources/Server/SignalHandlers.swift
//   Copyright 2025 oMLX contributors
//
// Changes from the original:
//   • The original always reaps the child, closing an orphan gap. Here the
//     orphan is often the point — with "keep serving on quit" on, the server
//     is meant to outlive us — so the reap closure is consulted at signal
//     time and may decline. The `atexit` belt-and-braces is kept for the
//     decline-to-reap case too, since it costs nothing.
//   • The child is spawned with POSIX_SPAWN_SETSID (see ProcessSpawn), so a
//     group-delivered signal never reaches it. These handlers are about *our*
//     death being clean, not about the child receiving anything.

import Foundation
import MLXBarCore
import Darwin

@MainActor
final class SignalHandlers {
    static let shared = SignalHandlers()
    private init() {}

    private var sources: [DispatchSourceSignal] = []
    /// Returns true when it actually terminated the child. Consulted rather
    /// than assumed — see the header note.
    private var reap: (() -> Bool)?
    private var atexitRegistered = false

    /// Install (or replace) the handlers. Safe to call more than once.
    func install(reap: @escaping () -> Bool) {
        self.reap = reap

        // Tear down previously-registered sources so a second install() can't
        // leave a parallel set of handles routing into a stale closure.
        for source in sources { source.cancel() }
        sources.removeAll()

        for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            // Ignore at the C level so the default action can't kill us before
            // the DispatchSource handler runs.
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                _ = self?.reap?()
                // Not NSApp.terminate(_:) — the runloop may be wedged when a
                // signal arrives, and exit() always works.
                exit(0)
            }
            source.resume()
            sources.append(source)
        }

        if !atexitRegistered {
            atexitRegistered = true
            atexit {
                // atexit handlers can't capture context, so route through the
                // shared instance.
                //
                // `assumeIsolated` traps if this ever runs off the main thread,
                // and atexit runs on whichever thread called exit() — every
                // path we control is main, but a crash-on-quit would be a
                // miserable way to discover an exception. Check instead of
                // assuming: skipping the reap is a leaked child process, which
                // is recoverable and is already the default behaviour when
                // "keep serving on quit" is on.
                guard Thread.isMainThread else {
                    NSLog("mlx-bar: atexit off the main thread — skipping reap")
                    return
                }
                MainActor.assumeIsolated {
                    _ = SignalHandlers.shared.reap?()
                }
            }
        }
    }
}
