// SPDX-License-Identifier: Apache-2.0
//
// "Copy into mlx-bar": copies a model from a connected source into mlx-bar's
// own folder, with progress, verifies the copy, and leaves it ready to be
// registered (plan §4). The original is untouched; moving it to the Trash is
// a separate button with its own confirmation.
//
// In order:
//   1. Free space first: the model's size plus 10% (R18).
//   2. Copy into a hidden staging folder, `.copying-<name>-<id>`, which no
//      scan reads. Links are followed, so a Hugging Face cache entry becomes a
//      plain folder of real files. On one APFS volume each file is cloned
//      (instant, and no extra space until either copy changes); otherwise it
//      streams in 8 MB chunks with progress.
//   3. Verify every file: same size, same SHA-256 as the original. A cache
//      blob named by its SHA-256 is checked against that name too.
//   4. Write the receipt, `mlx-bar.json`, then rename staging into place as
//      `publisher--model`.
// Any failure or cancellation removes the staging folder, so nothing is left
// half-copied.

import CryptoKit
import Darwin
import Foundation

/// Free bytes on the volume holding a folder. Injected so tests can fake a
/// full disk.
public typealias RegistryFreeSpace = @Sendable (URL) -> Int64?

public enum ModelCopier {
    static let chunk = 8 * 1024 * 1024

    public static let systemFreeSpace: RegistryFreeSpace = { url in
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    struct Request: Sendable {
        var sourceRoot: String
        /// Relative paths of the model's own files.
        var files: [String]
        var modelsDir: URL
        /// `publisher--model`.
        var folderName: String
        var clientID: String
        var copiedFrom: String
    }

    static func destinationName(publisher: String?, name: String) -> String {
        publisher.map { "\($0)--\(name)" } ?? name
    }

    static func copy(
        _ request: Request,
        freeSpace: RegistryFreeSpace,
        progress: @Sendable (ModelCopyProgress) -> Void
    ) throws(ModelCopyFailure) -> URL {
        let fm = FileManager.default
        let destination = request.modelsDir.appendingPathComponent(request.folderName, isDirectory: true)

        // Case-insensitive: the Mac's disk treats them as one folder (R22).
        let existing = RegistryFiles.entries(request.modelsDir.path).map { $0.lowercased() }
        if existing.contains(request.folderName.lowercased()) {
            throw .destinationExists(destination.path)
        }

        // Resolve every file to its real file first.
        var plan: [(rel: String, real: String, size: Int64)] = []
        for rel in request.files where rel != FolderInspector.receiptName {
            let path = RegistryFiles.join(request.sourceRoot, rel)
            guard let real = RegistryFiles.realPath(path), let st = RegistryFiles.statFollowing(real), st.isRegularFile else {
                throw .failed("\(rel) can't be read")
            }
            plan.append((rel, real, st.size))
        }
        let total = plan.reduce(Int64(0)) { $0 + $1.size }

        progress(ModelCopyProgress(phase: .checkingSpace, bytesDone: 0, bytesTotal: total, currentFile: nil))
        try? fm.createDirectory(at: request.modelsDir, withIntermediateDirectories: true)
        let needed = Int64((Double(total) * (1 + RegistryTuning.spaceMargin)).rounded(.up))
        if let free = freeSpace(request.modelsDir), free < needed {
            throw .notEnoughSpace(needed: needed, available: free)
        }

        let staging = request.modelsDir.appendingPathComponent(
            ".copying-\(request.folderName)-\(UUID().uuidString.prefix(8))", isDirectory: true
        )
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            throw .failed(error.localizedDescription)
        }
        var succeeded = false
        defer { if !succeeded { try? fm.removeItem(at: staging) } }

        // Copy.
        var done: Int64 = 0
        for item in plan {
            if Task.isCancelled { throw .cancelled }
            let target = staging.appendingPathComponent(item.rel)
            do {
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            } catch {
                throw .failed(error.localizedDescription)
            }
            progress(ModelCopyProgress(phase: .copying, bytesDone: done, bytesTotal: total, currentFile: item.rel))
            if clonefile(item.real, target.path, 0) == 0 {
                done += item.size
            } else {
                try stream(from: item.real, to: target.path) { n in
                    done += n
                    progress(ModelCopyProgress(phase: .copying, bytesDone: done, bytesTotal: total, currentFile: item.rel))
                }
            }
        }

        // Verify.
        var receiptFiles: [ModelReceipt.File] = []
        var verified: Int64 = 0
        for item in plan {
            if Task.isCancelled { throw .cancelled }
            progress(ModelCopyProgress(phase: .verifying, bytesDone: verified, bytesTotal: total, currentFile: item.rel))
            let target = staging.appendingPathComponent(item.rel).path
            guard RegistryFiles.statFollowing(target)?.size == item.size else { throw .verificationFailed(item.rel) }
            let original = try sha256(item.real)
            let copy = try sha256(target)
            guard original == copy else { throw .verificationFailed(item.rel) }
            // A cache blob is named by its SHA-256: check against that too.
            let blobName = (item.real as NSString).lastPathComponent
            if blobName.count == 64, blobName.allSatisfy(\.isHexDigit), blobName.lowercased() != copy {
                throw .verificationFailed(item.rel)
            }
            receiptFiles.append(ModelReceipt.File(path: item.rel, size: item.size, sha256: copy))
            verified += item.size
        }

        // Receipt, then into place.
        progress(ModelCopyProgress(phase: .registering, bytesDone: total, bytesTotal: total, currentFile: nil))
        let receipt = ModelReceipt(
            status: ModelReceipt.complete, repo: request.clientID, copiedFrom: request.copiedFrom, files: receiptFiles
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(receipt).write(to: staging.appendingPathComponent(FolderInspector.receiptName), options: .atomic)
            if fm.fileExists(atPath: destination.path) { throw ModelCopyFailure.destinationExists(destination.path) }
            try fm.moveItem(at: staging, to: destination)
        } catch let failure as ModelCopyFailure {
            throw failure
        } catch {
            throw .failed(error.localizedDescription)
        }
        succeeded = true
        progress(ModelCopyProgress(phase: .done, bytesDone: total, bytesTotal: total, currentFile: nil))
        return destination
    }

    private static func stream(from source: String, to target: String, advanced: (Int64) -> Void) throws(ModelCopyFailure) {
        guard let input = FileHandle(forReadingAtPath: source) else { throw .failed("can't read \(source)") }
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: target, contents: nil),
              let output = FileHandle(forWritingAtPath: target)
        else { throw .failed("can't write \(target)") }
        defer { try? output.close() }
        do {
            while true {
                if Task.isCancelled { throw ModelCopyFailure.cancelled }
                guard let data = try input.read(upToCount: chunk), !data.isEmpty else { break }
                try output.write(contentsOf: data)
                advanced(Int64(data.count))
            }
        } catch let failure as ModelCopyFailure {
            throw failure
        } catch {
            throw .failed(error.localizedDescription)
        }
    }

    static func sha256(_ path: String) throws(ModelCopyFailure) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw .failed("can't read \(path)") }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let data = try handle.read(upToCount: chunk), !data.isEmpty {
                if Task.isCancelled { throw ModelCopyFailure.cancelled }
                hasher.update(data: data)
            }
        } catch let failure as ModelCopyFailure {
            throw failure
        } catch {
            throw .failed(error.localizedDescription)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
