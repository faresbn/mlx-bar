// SPDX-License-Identifier: Apache-2.0
//
// Tells the registry when a source folder changes, through FSEvents
// (macOS's change notifications), so it rescans on change rather than on
// every menu open (plan §12, O6). Folder-level events, coalesced over a
// second: a download writing a shard produces one rescan, not thousands.
//
// `kFSEventStreamCreateFlagWatchRoot` also reports the watched folder itself
// being renamed or removed, which is how a source goes "missing" (S4). A
// missing folder can't be watched, so the registry also checks missing
// sources on a slow timer and they come back by themselves.

import CoreServices
import Foundation

/// Owns one FSEvents stream. The stream calls back on a private serial
/// queue; every use of `stream` happens on that queue too, which is what
/// makes the unchecked Sendable sound.
final class SourceWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.github.faresbn.mlx-bar.source-watcher")
    private var stream: FSEventStreamRef?
    private let handler: @Sendable ([String]) -> Void
    private let latency: CFTimeInterval

    init(latency: CFTimeInterval = 1.0, handler: @escaping @Sendable ([String]) -> Void) {
        self.latency = latency
        self.handler = handler
    }

    deinit {
        // On the stream's queue, so no callback is mid-flight with `self`.
        queue.sync {
            if let stream { Self.teardown(stream) }
        }
    }

    /// Watches exactly these folders, replacing whatever was watched before.
    func watch(_ paths: [String]) {
        queue.sync {
            if let stream { Self.teardown(stream) }
            stream = nil
            let existing = paths.filter { RegistryFiles.isDirectory($0) }
            guard !existing.isEmpty else { return }

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil, release: nil, copyDescription: nil
            )
            let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
                guard let info else { return }
                let watcher = Unmanaged<SourceWatcher>.fromOpaque(info).takeUnretainedValue()
                let cfArray = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue()
                let changed = (cfArray as? [String]) ?? []
                if !changed.isEmpty || count > 0 { watcher.handler(changed) }
            }
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
            )
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault, callback, &context, existing as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
            ) else { return }
            FSEventStreamSetDispatchQueue(created, queue)
            FSEventStreamStart(created)
            stream = created
        }
    }

    func stop() {
        queue.sync {
            if let stream { Self.teardown(stream) }
            stream = nil
        }
    }

    private static func teardown(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
