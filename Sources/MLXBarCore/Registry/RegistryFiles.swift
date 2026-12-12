// SPDX-License-Identifier: Apache-2.0
//
// Low-level file facts the registry is built on: exact resolved paths, what
// a path is without following it, sizes and identities of the real files
// behind links, and the header of a safetensors file.
//
// Everything here reads; nothing writes.
//
// Why resolved paths and real files matter: a Hugging Face cache stores each
// file as a link into a shared store, so a link's own size is a few bytes
// (the link-size bug, research §11). And a model's identity is the exact
// resolved path of its folder, never a substring match (bug 6).

import Darwin
import Foundation

/// The device and inode of a real file: two paths with the same `ModelFileID`
/// are the same bytes on disk (a link, or a hard link).
public struct ModelFileID: Hashable, Codable, Sendable, Comparable {
    public let device: UInt64
    public let inode: UInt64

    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    public static func < (a: ModelFileID, b: ModelFileID) -> Bool {
        (a.device, a.inode) < (b.device, b.inode)
    }
}

enum RegistryPathKind: Equatable, Sendable {
    case missing
    case file
    case directory
    case symlink
    case other
}

struct RegistryStat: Sendable {
    let size: Int64
    let id: ModelFileID
    let modified: Date
    let isDirectory: Bool
    let isRegularFile: Bool
}

enum RegistryFiles {
    /// The exact resolved path, with every link in every component followed.
    /// nil when the path doesn't exist or a link in it dangles.
    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// What the path itself is, without following a final link.
    static func kind(_ path: String) -> RegistryPathKind {
        var st = Darwin.stat()
        guard lstat(path, &st) == 0 else { return .missing }
        switch st.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .symlink
        default: return .other
        }
    }

    /// `stat`, following links. nil when missing or dangling.
    static func statFollowing(_ path: String) -> RegistryStat? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else { return nil }
        let mode = st.st_mode & S_IFMT
        let mtime = Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        return RegistryStat(
            size: Int64(st.st_size),
            id: ModelFileID(device: UInt64(UInt32(bitPattern: st.st_dev)), inode: UInt64(st.st_ino)),
            modified: mtime,
            isDirectory: mode == S_IFDIR,
            isRegularFile: mode == S_IFREG
        )
    }

    /// `lstat`'s modification time, for a link whose target may be gone.
    static func linkModified(_ path: String) -> Date? {
        var st = Darwin.stat()
        guard lstat(path, &st) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
    }

    static func isDirectory(_ path: String) -> Bool {
        statFollowing(path)?.isDirectory == true
    }

    /// Directory entries, hidden ones included, `.DS_Store` excluded. Empty
    /// when the folder can't be read.
    static func entries(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
            .filter { $0 != ".DS_Store" }
            .sorted()
    }

    /// True when `child` is strictly inside `parent` (both already resolved).
    static func isStrictlyInside(_ child: String, _ parent: String) -> Bool {
        let p = parent.hasSuffix("/") ? parent : parent + "/"
        return child.hasPrefix(p) && child.count > p.count
    }

    /// Joins a relative path onto a folder path.
    static func join(_ base: String, _ relative: String) -> String {
        relative.isEmpty ? base : (base as NSString).appendingPathComponent(relative)
    }

    /// Reads a JSON object, or nil.
    static func readJSONObject(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        return obj as? [String: Any]
    }
}

// MARK: - Walking a folder

/// One file found under a model folder.
struct RegistryWalkedFile: Sendable {
    /// Relative to the folder walked.
    let relativePath: String
    let isLink: Bool
    /// The real file behind it; nil when a link dangles.
    let realPath: String?
    let size: Int64
    let id: ModelFileID?
    let modified: Date?
    /// Under a hidden folder, or itself hidden. Not part of the model, but
    /// where partial downloads live (`.cache/huggingface/download/*.incomplete`).
    let isHidden: Bool

    var name: String { (relativePath as NSString).lastPathComponent }
    var isDangling: Bool { realPath == nil }
}

enum RegistryFolderWalker {
    /// Deep enough for `optiq/`, `1_Pooling/` and
    /// `.cache/huggingface/download/`.
    static let maxDepth = 4
    /// A folder with more files than this isn't a model; stop counting.
    static let maxFiles = 5000

    /// Every file under `root`, following links to real files and into
    /// linked folders (bounded by depth, so a link loop can't run forever).
    static func walk(_ root: String) -> (files: [RegistryWalkedFile], hitLimit: Bool) {
        var out: [RegistryWalkedFile] = []
        var hitLimit = false

        func visit(_ dir: String, _ rel: String, _ depth: Int, _ hidden: Bool) {
            guard depth <= maxDepth else { hitLimit = true; return }
            for name in RegistryFiles.entries(dir) {
                if out.count >= maxFiles { hitLimit = true; return }
                let path = RegistryFiles.join(dir, name)
                let relPath = rel.isEmpty ? name : rel + "/" + name
                let isHidden = hidden || name.hasPrefix(".")
                let kind = RegistryFiles.kind(path)
                let st = RegistryFiles.statFollowing(path)
                if let st, st.isDirectory {
                    visit(path, relPath, depth + 1, isHidden)
                    continue
                }
                guard kind == .file || kind == .symlink else { continue }
                let real = kind == .symlink ? RegistryFiles.realPath(path) : path
                out.append(RegistryWalkedFile(
                    relativePath: relPath,
                    isLink: kind == .symlink,
                    realPath: st == nil ? nil : real,
                    size: st?.size ?? 0,
                    id: st?.id,
                    modified: st?.modified ?? RegistryFiles.linkModified(path),
                    isHidden: isHidden
                ))
            }
        }
        visit(root, "", 1, false)
        return (out, hitLimit)
    }
}

// MARK: - Safetensors

/// The JSON header at the start of a safetensors file: tensor names, where
/// the data ends, and the `__metadata__` map (mlx-lm writes
/// `{"format": "mlx"}` there).
struct SafetensorsHeader: Sendable {
    let tensorNames: [String]
    let metadata: [String: String]
    /// 8 + header length + the largest data offset. A file shorter than this
    /// was cut off.
    let expectedFileSize: Int64

    /// Headers above this are treated as unreadable rather than read.
    static let maxHeaderBytes: UInt64 = 64 * 1024 * 1024

    /// No single weight file is anywhere near this (1 TB).
    static let maxDataBytes: Int64 = 1 << 40

    static func read(_ path: String) -> SafetensorsHeader? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let lenData = try? handle.read(upToCount: 8), lenData.count == 8 else { return nil }
        let length = lenData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
        guard length > 1, length < maxHeaderBytes,
              let body = try? handle.read(upToCount: Int(length)), body.count == Int(length),
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else { return nil }

        var names: [String] = []
        var maxEnd: Int64 = 0
        var metadata: [String: String] = [:]
        for (key, value) in obj {
            if key == "__metadata__" {
                for (k, v) in (value as? [String: Any]) ?? [:] {
                    if let s = v as? String { metadata[k] = s }
                }
                continue
            }
            names.append(key)
            if let entry = value as? [String: Any],
               let offsets = entry["data_offsets"] as? [NSNumber], offsets.count == 2 {
                // A header is untrusted input: negative or absurd offsets
                // make the file unreadable, never a crash.
                let start = offsets[0].int64Value, end = offsets[1].int64Value
                guard start >= 0, end >= start, end <= maxDataBytes else { return nil }
                maxEnd = max(maxEnd, end)
            }
        }
        let (headerEnd, o1) = Int64(8).addingReportingOverflow(Int64(length))
        let (expected, o2) = headerEnd.addingReportingOverflow(maxEnd)
        guard !o1, !o2 else { return nil }
        return SafetensorsHeader(
            tensorNames: names.sorted(),
            metadata: metadata,
            expectedFileSize: expected
        )
    }
}
