// SPDX-License-Identifier: Apache-2.0
//
// Where the installed optiq is. M1's EngineManager owns the install, and
// EngineLayout (core) is the one description of its folders:
// `engines/optiq/current` names the version folder, and the entry point is
// `engines/optiq/<folder>/bin/optiq`.

import Foundation
import MLXBarCore

enum EngineLocator {
    static func optiqExecutable(enginesDir: URL = AppPaths.enginesDir) -> URL? {
        EngineLayout(enginesDir: enginesDir).currentExecutable(.optiq)
    }
}
