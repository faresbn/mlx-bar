// SPDX-License-Identifier: Apache-2.0
//
// macOS 27's loader refuses a binary whose LC_SYMTAB string table isn't
// 8-byte aligned ("mis-aligned LINKEDIT string pool"). The fault is per
// binary, not per package, so after an install every Mach-O file in the
// environment is checked (notes/installer.md §2; spike
// `spikes/macho-align.swift`, which this is ported from). Read-only.

import Foundation

public enum MachOAlignment {
    private static let mhMagic64: UInt32 = 0xfeedfacf
    private static let fatMagic: UInt32 = 0xcafebabe
    private static let fatMagic64: UInt32 = 0xcafebabf
    private static let lcSymtab: UInt32 = 0x2

    /// Files under `root` with an arm64 (or thin 64-bit) slice whose string
    /// table offset isn't a multiple of 8, relative to `root`.
    public static func misaligned(under root: URL) -> [String] {
        var bad: [String] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        let base = root.standardizedFileURL.path + "/"
        for case let url as URL in walker {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            let head = (try? h.read(upToCount: 4)) ?? Data()
            try? h.close()
            guard head.count == 4 else { continue }
            let m = u32(head, 0)
            guard m == mhMagic64 || u32(head, 0, big: true) == fatMagic || u32(head, 0, big: true) == fatMagic64 else { continue }
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { continue }
            if hasMisalignedSlice(data) {
                bad.append(url.standardizedFileURL.path.replacingOccurrences(of: base, with: ""))
            }
        }
        return bad.sorted()
    }

    static func hasMisalignedSlice(_ d: Data) -> Bool {
        if u32(d, 0) == mhMagic64 {
            if let so = stroff(d, base: 0) { return so % 8 != 0 }
            return false
        }
        let magic = u32(d, 0, big: true)
        guard magic == fatMagic || magic == fatMagic64 else { return false }
        let is64 = magic == fatMagic64
        let n = Int(u32(d, 4, big: true))
        for i in 0..<min(n, 16) {
            let e = 8 + i * (is64 ? 32 : 20)
            let cpu = u32(d, e, big: true)
            guard cpu != 0x01000007 else { continue }   // x86_64 isn't loaded here
            let off = is64 ? Int(u64(d, e + 8, big: true)) : Int(u32(d, e + 8, big: true))
            guard u32(d, off) == mhMagic64, let so = stroff(d, base: off) else { continue }
            if so % 8 != 0 { return true }
        }
        return false
    }

    static func stroff(_ d: Data, base: Int) -> UInt32? {
        let ncmds = Int(u32(d, base + 16))
        var p = base + 32   // sizeof(mach_header_64)
        for _ in 0..<min(ncmds, 4096) {
            let cmd = u32(d, p), size = Int(u32(d, p + 4))
            if cmd == lcSymtab { return u32(d, p + 16) }
            guard size > 0 else { break }
            p += size
        }
        return nil
    }

    static func u32(_ d: Data, _ o: Int, big: Bool = false) -> UInt32 {
        guard o >= 0, o + 4 <= d.count else { return 0 }
        let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }
        return big ? UInt32(bigEndian: v) : UInt32(littleEndian: v)
    }

    static func u64(_ d: Data, _ o: Int, big: Bool) -> UInt64 {
        guard o >= 0, o + 8 <= d.count else { return 0 }
        let v = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }
        return big ? UInt64(bigEndian: v) : UInt64(littleEndian: v)
    }

    /// Which installed package owns each file (paths relative to the
    /// environment), from the packages' RECORD files.
    public static func owningPackages(of files: [String], environment: URL) -> [String: String] {
        guard !files.isEmpty else { return [:] }
        let lib = environment.appendingPathComponent("lib")
        let pythons = (try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []
        var out: [String: String] = [:]
        for py in pythons where py.hasPrefix("python") {
            let site = lib.appendingPathComponent(py).appendingPathComponent("site-packages")
            let sitePrefix = "lib/\(py)/site-packages/"
            let dists = (try? FileManager.default.contentsOfDirectory(atPath: site.path)) ?? []
            for dist in dists where dist.hasSuffix(".dist-info") {
                let name = EngineLock.normalise(String(dist.dropLast(".dist-info".count)
                    .split(separator: "-").first ?? ""))
                guard let record = try? String(contentsOf: site.appendingPathComponent(dist).appendingPathComponent("RECORD"), encoding: .utf8) else { continue }
                for line in record.split(separator: "\n") {
                    let path = sitePrefix + String(line.split(separator: ",").first ?? "")
                    if files.contains(path) { out[path] = name }
                }
            }
        }
        return out
    }
}
