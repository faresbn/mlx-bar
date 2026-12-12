// SPDX-License-Identifier: Apache-2.0
//
// Removing mlx-bar cleanly (plan §12, S6): "Move all mlx-bar data to the
// Trash" in Settings → General.
//
// In order: stop every engine and download (every supervised process,
// whatever it is), remove the login item and the Terminal links, then move
// the whole data folder to the Trash, after the confirmation names its size.
// The caller quits mlx-bar straight after, because a running mlx-bar would
// only recreate its folder.
//
// Models in folders you connected are never touched: they're outside the
// data folder, and moving a folder to the Trash moves links inside it, not
// what they point to.

import Foundation
import ServiceManagement

public struct DataFolderSummary: Sendable, Equatable {
    public var path: URL
    public var bytes: Int64
}

public struct DataRemoval: Sendable {
    public var baseDir: URL
    /// Stops engines cleanly first (M3, M5); the supervised processes are
    /// stopped after it regardless.
    public var stopEngines: @Sendable () async -> Void
    public var removeLoginItem: @Sendable () async -> Void
    public var terminalLinks: TerminalLinks
    public var trash: @Sendable (URL) throws -> Void

    public init(
        baseDir: URL = AppPaths.baseDir,
        stopEngines: @escaping @Sendable () async -> Void = {},
        removeLoginItem: @escaping @Sendable () async -> Void = DataRemoval.unregisterLoginItem,
        terminalLinks: TerminalLinks = TerminalLinks(),
        trash: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) {
        self.baseDir = baseDir
        self.stopEngines = stopEngines
        self.removeLoginItem = removeLoginItem
        self.terminalLinks = terminalLinks
        self.trash = trash
    }

    /// For Settings → General and the confirmation: where, and how big.
    public func summary() async -> DataFolderSummary {
        let dir = baseDir
        let bytes = await Task.detached { EngineLayout.allocatedSize(of: dir) }.value
        return DataFolderSummary(path: dir, bytes: bytes)
    }

    public struct Outcome: Sendable, Equatable {
        public var stopped: [String]
        public var stuck: [String]
        public var trashed: Bool
    }

    /// Everything after the confirmation. Quit right after.
    @discardableResult
    public func moveAllToTrash() async throws -> Outcome {
        await stopEngines()
        let report = SupervisorSweep.stopAll(runDir: baseDir.appendingPathComponent("run", isDirectory: true))
        // A process that couldn't be stopped keeps its record, and the folder
        // stays, so the next launch can still find and stop it; you're told
        // which (consultation 7).
        guard report.stuck.isEmpty else { throw DataRemovalError.processesStillRunning(report.stuck) }
        await removeLoginItem()
        await terminalLinks.remove()
        try trash(baseDir)
        return Outcome(stopped: report.cleared, stuck: report.stuck, trashed: true)
    }

    public static let unregisterLoginItem: @Sendable () async -> Void = {
        let service = SMAppService.mainApp
        if service.status == .enabled || service.status == .requiresApproval {
            try? await service.unregister()
        }
    }
}

public enum DataRemovalError: Error, Equatable, CustomStringConvertible {
    case processesStillRunning([String])

    public var description: String {
        switch self {
        case .processesStillRunning(let labels):
            "these processes couldn't be stopped, so nothing was moved: \(labels.joined(separator: ", ")). Restart the Mac, then try again."
        }
    }
}
