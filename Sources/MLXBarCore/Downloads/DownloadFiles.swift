// SPDX-License-Identifier: Apache-2.0
//
// Reading a download's folder: progress from the bytes on disk, the final
// verification, and the receipt.
//
// Progress (plan §6): `hf download --local-dir` writes each file as
// `.cache/huggingface/download/<hash>.<etag>.<random>.incomplete` and
// renames it into place when it's done (huggingface_hub 1.33,
// `file_download.py:2003`). So the bytes done are each receipt file that's in
// place (up to its expected size) plus every `.incomplete` file's allocated
// size. Allocated, not logical: a transfer that sets a file's length up front
// would otherwise look finished. Reading hf's own output would break
// whenever it changes.
//
// Resuming is per file, not per byte: hf names each attempt's partial file
// with a fresh random suffix and opens it for writing from the start, so a
// file cut off part-way starts again from zero, and the old partial is never
// read. Measured on this Mac (2026-11-15): a crash with 2.08 GB of the
// 5.35 GB shard written re-downloaded the whole shard. So a stale partial
// counts for nothing: it isn't counted toward what's resumable or the disk
// check, and it's deleted before hf runs again.
//
// Verification: every receipt file is a regular file (not a link, R4) inside
// the folder, of the expected size, with the Hub's SHA-256 for LFS and Xet
// files, or its git blob id for the small ones.

import CryptoKit
import Darwin
import Foundation

enum DownloadFiles {
    static let bookkeeping = ".cache/huggingface"
    static let chunk = 8 * 1024 * 1024

    // MARK: - The receipt

    static func receiptURL(_ folder: URL) -> URL { folder.appendingPathComponent(FolderInspector.receiptName) }

    static func readReceipt(_ folder: URL) -> ModelReceipt? {
        ModelReceipt.read(receiptURL(folder).path)
    }

    static func writeReceipt(_ receipt: ModelReceipt, to folder: URL) throws(DownloadError) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try encoder.encode(receipt).write(to: receiptURL(folder), options: .atomic)
        } catch {
            throw .io("Couldn't write the download's receipt: \(error.localizedDescription)")
        }
    }

    static func receipt(for check: DownloadCheck, status: String) -> ModelReceipt {
        ModelReceipt(
            status: status, repo: check.repo, revision: check.revision,
            files: check.files.map { ModelReceipt.File(path: $0.path, size: $0.size, sha256: $0.sha256, gitOID: $0.gitOID) }
        )
    }

    // MARK: - Progress

    struct FileStat { var size: Int64; var allocated: Int64; var isRegular: Bool; var isLink: Bool }

    static func lstatFile(_ path: String) -> FileStat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let type = st.st_mode & S_IFMT
        return FileStat(size: Int64(st.st_size), allocated: Int64(st.st_blocks) * 512,
                        isRegular: type == S_IFREG, isLink: type == S_IFLNK)
    }

    /// Bytes on disk toward the receipt's total: the files in place, plus,
    /// with `partials`, what the running hf has written of the rest. Without
    /// it, what a resume keeps.
    static func bytesOnDisk(folder: URL, files: [ModelReceipt.File], partials: Bool = true) -> Int64 {
        var done: Int64 = 0
        for f in files {
            if let st = lstatFile(folder.appendingPathComponent(f.path).path), st.isRegular {
                done += min(st.size, f.size)
            }
        }
        if partials {
            for url in partialFiles(folder) {
                if let st = lstatFile(url.path), st.isRegular { done += min(st.size, st.allocated) }
            }
        }
        let total = files.reduce(Int64(0)) { $0 + $1.size }
        return min(done, total)
    }

    /// hf's partial files.
    static func partialFiles(_ folder: URL) -> [URL] {
        let dir = folder.appendingPathComponent(bookkeeping).appendingPathComponent("download")
        guard let walker = FileManager.default.enumerator(atPath: dir.path) else { return [] }
        return walker.compactMap { ($0 as? String).flatMap { $0.hasSuffix(".incomplete") ? dir.appendingPathComponent($0) : nil } }
    }

    /// Before hf runs again: an earlier attempt's partial files are never
    /// reused, so they only take space and inflate progress.
    @discardableResult
    static func removeStalePartials(_ folder: URL) -> Int64 {
        var freed: Int64 = 0
        for url in partialFiles(folder) {
            guard let st = lstatFile(url.path), st.isRegular else { continue }
            if (try? FileManager.default.removeItem(at: url)) != nil { freed += st.allocated }
        }
        return freed
    }

    /// Every file is in place at its full size (so a resume can go straight
    /// to verifying).
    static func allPresent(folder: URL, files: [ModelReceipt.File]) -> Bool {
        files.allSatisfy { f in
            guard let st = lstatFile(folder.appendingPathComponent(f.path).path) else { return false }
            return st.isRegular && st.size == f.size
        }
    }

    // MARK: - Verification

    /// The files that fail, by relative path. `progress` gets bytes checked
    /// so far.
    static func verify(folder: URL, files: [ModelReceipt.File], progress: (Int64) -> Void) -> [String] {
        var failed: [String] = []
        var checked: Int64 = 0
        let root = (folder.path as NSString).resolvingSymlinksInPath
        for f in files {
            if Task.isCancelled { return failed + ["(cancelled)"] }
            let path = folder.appendingPathComponent(f.path).path
            guard let st = lstatFile(path), st.isRegular, !st.isLink, st.size == f.size else {
                failed.append(f.path); checked += f.size; progress(checked); continue
            }
            // No link anywhere on the way: the real path is the expected one.
            let real = (path as NSString).resolvingSymlinksInPath
            guard real == (root as NSString).appendingPathComponent(f.path) else {
                failed.append(f.path); checked += f.size; progress(checked); continue
            }
            let ok: Bool
            if let sha = f.sha256 {
                ok = hash(path, gitSize: nil, progress: { checked += $0; progress(checked) }) == sha.lowercased()
            } else if let oid = f.gitOID {
                ok = hash(path, gitSize: f.size, progress: { checked += $0; progress(checked) }) == oid.lowercased()
            } else {
                // No checksum (a receipt from before every listing needed
                // one): not verified, so it's fetched again (R4, peer re-check).
                checked += f.size
                progress(checked)
                ok = false
            }
            if !ok { failed.append(f.path) }
        }
        return failed
    }

    /// SHA-256 of the content, or with `gitSize` the git blob id:
    /// SHA-1 of "blob <size>\0" followed by the content.
    static func hash(_ path: String, gitSize: Int64?, progress: (Int64) -> Void) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        if let gitSize {
            var h = Insecure.SHA1()
            h.update(data: Data("blob \(gitSize)\0".utf8))
            while let data = try? handle.read(upToCount: chunk), !data.isEmpty {
                h.update(data: data)
                progress(Int64(data.count))
            }
            return h.finalize().map { String(format: "%02x", $0) }.joined()
        }
        var h = SHA256()
        while let data = try? handle.read(upToCount: chunk), !data.isEmpty {
            if Task.isCancelled { return nil }
            h.update(data: data)
            progress(Int64(data.count))
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Removes failed files and hf's notes about them, so running hf again
    /// fetches them afresh.
    static func removeFailed(_ paths: [String], folder: URL) {
        let fm = FileManager.default
        for p in paths where DownloadSafety.isSafeFileName(p) {
            try? fm.removeItem(at: folder.appendingPathComponent(p))
            let notes = folder.appendingPathComponent(bookkeeping).appendingPathComponent("download")
            try? fm.removeItem(at: notes.appendingPathComponent(p + ".metadata"))
            try? fm.removeItem(at: notes.appendingPathComponent(p + ".lock"))
        }
    }

    /// hf's bookkeeping folder, and `.cache` with it if nothing else is in it.
    static func removeBookkeeping(_ folder: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: folder.appendingPathComponent(bookkeeping))
        let cache = folder.appendingPathComponent(".cache")
        if let left = try? fm.contentsOfDirectory(atPath: cache.path), left.isEmpty {
            try? fm.removeItem(at: cache)
        }
    }
}
