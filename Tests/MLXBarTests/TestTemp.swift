// SPDX-License-Identifier: Apache-2.0
//
// The folder tests write temporary files to.
//
// `FileManager.temporaryDirectory` ignores TMPDIR when tests run under
// `swift test` (it returns the per-user folder in /var/folders), so tests
// that used it wrote outside the repo despite Scripts/test.sh. Every test
// uses this instead: TMPDIR when it's set, which test.sh points into
// .build.nosync.

import Foundation

enum TestTemp {
    static var dir: URL {
        if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            let url = URL(fileURLWithPath: tmp, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        return FileManager.default.temporaryDirectory
    }
}
