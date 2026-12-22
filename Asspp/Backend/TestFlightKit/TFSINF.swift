//
//  TFSINF.swift
//  Asspp
//
//  Ported from iPadn (https://github.com/mengangs/ipadn) by mengangs,
//  TestFlightKit/TFSINF.swift, with adaptations for Asspp (see
//  REWRITE_NOTES.md). Thank you to the iPadn author and contributors.
//
//  Copyright (C) mengangs and iPadn contributors.
//  This file is part of a combined work distributed under the
//  GNU General Public License, version 2. See LICENSE at the
//  repository root and NOTICE.md for third-party notices.
//

import Foundation

/// Writes `Payload/<App>.app/SC_Info/<name>.sinf` into a finished IPA.
///
/// The blobs come from the install metadata's `sinf` plist; the member names come from
/// the app's own `SC_Info/Manifest.plist` (`SinfPaths`), or from `CFBundleExecutable`
/// when that manifest is absent. Asspp adaptation: iPadn rewrote the
/// archive through C shims (`tf_add_sinf` / `tf_zip_*`) from its
/// native AppleAuth archive, which is not in the reference
/// repository. The rewrite here is pure Swift (`TFZipAppender`):
/// existing members are copied byte-for-byte, SINF members are
/// appended (or replace a same-named member's central record), and
/// the central directory is rebuilt. ZIP64 archives are refused
/// loudly instead of being rewritten incorrectly.
public enum TFSINF {

    public struct Report: Sendable {
        public var paths: [String] = []
        public var sizes: [Int] = []
        public var members: Int = 0
        /// Number of SINF entries newly added (not replacing an existing member of the same path).
        public var addedCount: Int = 0
    }

    public static func install(metadata: Data, ipa: URL) throws -> Report {
        guard let records = try records(fromMetadata: metadata), !records.isEmpty else {
            return Report()
        }
        var report = Report()
        let names = members(ipa: ipa)
        guard !names.isEmpty else {
            throw TFError.malformed("SINF: cannot open \(ipa.lastPathComponent)")
        }
        let existingNames = Set(names)
        guard let root = appRoot(in: names) else {
            throw TFError.malformed("SINF: no Payload/<App>.app/Info.plist in IPA")
        }
        let paths = try sinfPaths(root: root, names: names, ipa: ipa)
        guard paths.count == records.count else {
            throw TFError.malformed("SINF: \(records.count) records but \(paths.count) manifest paths")
        }
        var entries: [(name: String, data: Data)] = []
        var seenAdded = Set<String>()
        for (index, record) in records.enumerated() {
            let entry = root + paths[index]
            try validate(entry: entry)
            entries.append((entry, record))
            if !existingNames.contains(entry) && seenAdded.insert(entry).inserted {
                report.addedCount += 1
            }
            report.paths.append(entry)
            report.sizes.append(record.count)
        }
        try TFZipAppender.add(entries: entries, to: ipa)
        report.members = memberCount(ipa: ipa)
        guard report.members > 0 else {
            throw TFError.malformed("SINF: cannot reopen \(ipa.lastPathComponent)")
        }
        for (index, entry) in report.paths.enumerated() {
            try verify(ipa: ipa, entry: entry, expected: records[index])
        }
        return report
    }

    /// Structural verification: the central directory parses and
    /// every non-empty member's local header + first bytes inflate.
    /// (iPadn's libzip shim verified every CRC; the pure-Swift
    /// reader does not stream whole members, so this is deliberately
    /// not claimed as a CRC check.)
    public static func verifyArchive(ipa: URL) throws -> Int {
        guard let reader = try? ZipReader(url: ipa) else {
            throw TFError.malformed("testzip: cannot open \(ipa.lastPathComponent)")
        }
        for name in reader.entire where !name.hasSuffix("/") {
            guard let size = reader.uncompressedSize(named: name) else {
                throw TFError.malformed("testzip: \(name) 不在中央目录")
            }
            if size > 0, reader.prefix(named: name, maxBytes: 1) == nil {
                throw TFError.malformed("testzip: \(name) 无法解压")
            }
        }
        return reader.entire.count
    }

    public static func memberCount(ipa: URL) -> Int {
        (try? ZipReader(url: ipa))?.entire.count ?? -1
    }

    public static func members(ipa: URL) -> [String] {
        (try? ZipReader(url: ipa))?.entire ?? []
    }

    /// `CFBundleIdentifier` of the single top-level `Payload/<App>.app` in the archive.
    public static func bundleID(ipa: URL) -> String? {
        guard let root = appRoot(in: members(ipa: ipa)),
              let data = read(ipa: ipa, entry: root + "Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let value = plist["CFBundleIdentifier"] as? String else {
            return nil
        }
        return value
    }

    private static func mainExecutablePath(in names: [String], ipa: URL) -> String? {
        guard let root = appRoot(in: names),
              let data = read(ipa: ipa, entry: root + "Info.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let exe = plist["CFBundleExecutable"] as? String, !exe.isEmpty else {
            return nil
        }
        return root + exe
    }

    /// Counts Mach-O images whose `LC_ENCRYPTION_INFO*` still says encrypted (cryptid != 0).
    /// Reads only a 256 KiB header prefix via streaming decompression first so multi-hundred-MB
    /// game binaries (Unity/Unreal) are inspected without hitting RAM limits; falls back to full
    /// member reads up to `limit` only for FAT binaries whose slices start past the prefix.
    public static func encryptedMachOCount(ipa: URL, limit: Int = 96 << 20,
                                          skipped: inout [String]) -> Int {
        var count = 0
        let allNames = members(ipa: ipa)
        let mainExe = mainExecutablePath(in: allNames, ipa: ipa)
        let directory = try? ZipReader(url: ipa)
        let headerBytes = 256 << 10
        for name in allNames where isExecutableCandidate(name, mainExecutable: mainExe) {
            if let prefix = directory?.prefix(named: name, maxBytes: headerBytes) {
                switch inspectCryptid(of: prefix) {
                case .found(let cid):
                    if cid != 0 {
                        count += 1
                        skipped.append("enc:" + name)
                    }
                    continue
                case .notMachO:
                    continue
                case .needsFullSlice:
                    break
                }
            }
            if let declared = directory?.uncompressedSize(named: name), declared > limit {
                skipped.append(name)
                continue
            }
            guard let data = read(ipa: ipa, entry: name) else { continue }
            guard data.count <= limit else { skipped.append(name); continue }
            guard let cid = cryptid(of: data) else { continue }
            if cid != 0 {
                count += 1
                skipped.append("enc:" + name)
            }
        }
        return count
    }

    private static let nonExecutableExtensions: Set<String> = [
        "plist", "nib", "car", "png", "jpg", "jpeg", "gif", "webp", "svg", "pdf",
        "json", "strings", "stringsdict", "xcstrings", "xml", "html", "css", "js",
        "txt", "md", "rtf", "csv", "yaml", "yml", "toml", "ini", "cfg", "conf",
        "ttf", "otf", "ttc", "woff", "woff2", "wav", "mp3", "m4a", "aac", "ogg",
        "mp4", "mov", "m4v", "webm", "avi", "metallib", "momd", "mom", "omo",
        "storyboardc", "bundle", "lproj", "scn", "usdz", "dae", "obj", "mtl",
        "assets", "asset", "ress", "resource", "unity3d", "pak", "bin", "dat",
        "db", "sqlite", "sqlite3", "realm", "sinf", "supf", "supp", "supx",
        "mobileprovision", "cer", "crt", "der", "pem", "p12", "xcent", "entitlements",
        "zip", "gz", "bz2", "xz", "lz4", "zst", "tar", "7z", "rar",
        "h", "m", "mm", "c", "cc", "cpp", "swift", "modulemap", "swiftmodule", "swiftdoc",
    ]

    static func isExecutableCandidate(_ name: String, mainExecutable: String? = nil) -> Bool {
        if let mainExecutable, name == mainExecutable { return true }
        guard name.hasPrefix("Payload/"), !name.hasSuffix("/") else { return false }
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard let lastSub = parts.last, !lastSub.isEmpty else { return false }
        let last = String(lastSub)
        if last.hasPrefix(".") { return false }
        // Payload/<App>.app/Frameworks/<lib>.dylib
        if parts.count == 4, parts[2] == "Frameworks", last.lowercased().hasSuffix(".dylib") {
            return true
        }
        // Payload/<App>.app/<exe>, Payload/<App>.app/PlugIns/<X>.appex/<exe>,
        // Payload/<App>.app/Frameworks/<Y>.framework/<binary>
        guard parts.count == 3 || parts.count == 5 else { return false }
        if parts.count == 5 {
            let parent = parts[2]
            guard parent == "Frameworks" || parent == "PlugIns" else { return false }
        }
        if let dot = last.lastIndex(of: ".") {
            let ext = last[last.index(after: dot)...].lowercased()
            if nonExecutableExtensions.contains(ext) { return false }
        }
        return true
    }

    private enum CryptidInspection {
        case found(Int32)
        case notMachO
        case needsFullSlice
    }

    /// Reads the `LC_ENCRYPTION_INFO*` cryptid of a thin or FAT Mach-O binary.
    /// Returns a non-zero cryptid if any slice is encrypted, 0 if slices have cryptid == 0,
    /// or `nil` if the bytes are not a Mach-O with encryption info.
    static func cryptid(of data: Data) -> Int32? {
        switch inspectCryptid(of: data) {
        case .found(let cid): return cid
        case .notMachO, .needsFullSlice: return nil
        }
    }

    private static func inspectCryptid(of data: Data) -> CryptidInspection {
        guard data.count >= 32 else { return .notMachO }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        switch magic {
        case 0xFEEDFACF, 0xFEEDFACE:
            if let cid = thinCryptid(of: data, at: 0) { return .found(cid) }
            return .notMachO
        case 0xBEBAFECA, 0xCAFEBABE, 0xBFBAFECA, 0xCAFEBABF:
            // FAT Mach-O (32-bit or 64-bit, big-endian on disk -> 0xBEBAFECA / 0xBFBAFECA in LE).
            let isBigEndian = (magic == 0xBEBAFECA || magic == 0xBFBAFECA)
            let isFat64 = (magic == 0xBFBAFECA || magic == 0xCAFEBABF)
            let rawCount = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) }
            let nfat = Int(isBigEndian ? UInt32(bigEndian: rawCount) : rawCount)
            guard nfat > 0, nfat <= 16 else { return .notMachO }
            let entrySize = isFat64 ? 32 : 20
            guard 8 + nfat * entrySize <= data.count else { return .needsFullSlice }
            var sawZero = false
            var needsFull = false
            for idx in 0..<nfat {
                let entryOff = 8 + idx * entrySize
                let sliceOffset: Int
                if isFat64 {
                    let rawOff = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: entryOff + 8, as: UInt64.self) }
                    let val = isBigEndian ? UInt64(bigEndian: rawOff) : rawOff
                    guard val <= UInt64(Int.max) else { continue }
                    sliceOffset = Int(val)
                } else {
                    let rawOff = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: entryOff + 8, as: UInt32.self) }
                    sliceOffset = Int(isBigEndian ? UInt32(bigEndian: rawOff) : rawOff)
                }
                if sliceOffset + 32 > data.count {
                    needsFull = true
                    continue
                }
                if let cid = thinCryptid(of: data, at: sliceOffset) {
                    if cid != 0 { return .found(cid) }
                    sawZero = true
                }
            }
            if needsFull { return .needsFullSlice }
            return sawZero ? .found(0) : .notMachO
        default:
            return .notMachO
        }
    }

    private static func thinCryptid(of data: Data, at sliceOffset: Int) -> Int32? {
        guard sliceOffset >= 0, sliceOffset + 32 <= data.count else { return nil }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: sliceOffset, as: UInt32.self) }
        let is64: Bool
        switch magic {
        case 0xFEEDFACF: is64 = true
        case 0xFEEDFACE: is64 = false
        default: return nil
        }
        let headerSize = is64 ? 32 : 28
        let ncmds: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: sliceOffset + 16, as: UInt32.self) }
        var offset = sliceOffset + headerSize
        for _ in 0..<ncmds {
            guard offset + 8 <= data.count else { return nil }
            let cmd: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            let size: UInt32 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self) }
            let commandSize = Int(size)
            guard commandSize >= 8 else { return nil }
            if cmd == 0x21 || cmd == 0x2C {
                // encryption_info_command(_64): cmd(0), cmdsize(4), cryptoff(8), cryptsize(12), cryptid(16).
                if offset + 20 <= data.count {
                    return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 16, as: Int32.self) }
                }
                return nil
            }
            offset += commandSize
        }
        return nil
    }

    // MARK: metadata

    private static func records(fromMetadata metadata: Data) throws -> [Data]? {
        guard let root = try? JSONSerialization.jsonObject(with: metadata) else { return nil }
        // `sinf` is not top level: it lives at `data.sinf`, and `packages.full.sinf` carries a
        // copy. Search for the first string that parses as a `sinfs` plist.
        var candidates: [String] = []
        func walk(_ node: Any) {
            if let dictionary = node as? [String: Any] {
                for (key, value) in dictionary {
                    if key == "sinf", let text = value as? String, !text.isEmpty {
                        candidates.append(text)
                    }
                    walk(value)
                }
            } else if let array = node as? [Any] {
                for value in array { walk(value) }
            }
        }
        walk(root)
        guard !candidates.isEmpty else { return nil }

        var lastError: Error?
        for text in candidates {
            do {
                let parsed = try parse(text)
                if !parsed.isEmpty { return parsed }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    private static func parse(_ text: String) throws -> [Data] {
        let trimmed = text.drop { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
        var plistBytes: Data
        if trimmed.hasPrefix("<") {
            plistBytes = Data(trimmed.utf8)
        } else {
            guard let decoded = Data(base64Encoded: text) else { return [] }
            plistBytes = decoded
        }
        let parsed = try PropertyListSerialization.propertyList(from: plistBytes, options: [], format: nil)
        var array: [Any]?
        if let dictionary = parsed as? [String: Any] {
            array = dictionary["sinfs"] as? [Any]
        } else {
            array = parsed as? [Any]
        }
        guard let array, !array.isEmpty else { return [] }
        var records: [Data] = []
        for element in array {
            guard let dictionary = element as? [String: Any],
                  let blob = dictionary["sinf"] as? Data, !blob.isEmpty else {
                throw TFError.malformed("SINF: invalid record in metadata sinf plist")
            }
            records.append(blob)
        }
        return records
    }

    // MARK: archive inspection

    private static func appRoot(in names: [String]) -> String? {
        let candidates = names.filter {
            $0.hasPrefix("Payload/") && $0.hasSuffix(".app/Info.plist") &&
                $0.split(separator: "/").count == 3
        }
        guard candidates.count == 1, let name = candidates.first else { return nil }
        return String(name.dropLast("Info.plist".count))
    }

    private static func sinfPaths(root: String, names: [String], ipa: URL) throws -> [String] {
        let manifest = root + "SC_Info/Manifest.plist"
        if names.contains(manifest) {
            guard let data = read(ipa: ipa, entry: manifest) else {
                throw TFError.malformed("SINF: cannot read \(manifest)")
            }
            let parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            guard let dictionary = parsed as? [String: Any],
                  let paths = dictionary["SinfPaths"] as? [String], !paths.isEmpty else {
                throw TFError.malformed("SINF: \(manifest) has no SinfPaths")
            }
            return paths
        }
        let infoPath = root + "Info.plist"
        guard let data = read(ipa: ipa, entry: infoPath),
              let parsed = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let executable = parsed["CFBundleExecutable"] as? String, !executable.isEmpty else {
            throw TFError.malformed("SINF: cannot derive the executable name")
        }
        return ["SC_Info/\(executable).sinf"]
    }

    private static func read(ipa: URL, entry: String) -> Data? {
        // ZipReader caps members at 8 MiB, ample for Info.plist,
        // SC_Info/Manifest.plist and SINF blobs.
        (try? ZipReader(url: ipa))?.data(named: entry)
    }

    private static func validate(entry: String) throws {
        guard !entry.hasPrefix("/"), entry.hasSuffix(".sinf"),
              !entry.contains(".."), !entry.contains("\0"), !entry.contains("//"),
              entry.contains("/SC_Info/") else {
            throw TFError.malformed("SINF: unsafe member path \(entry)")
        }
    }

    private static func verify(ipa: URL, entry: String, expected: Data) throws {
        guard let data = read(ipa: ipa, entry: entry), data == expected else {
            throw TFError.malformed("SINF: verification of \(entry) failed")
        }
    }

}

/// Pure-Swift ZIP append/replace used by `TFSINF.install`.
///
/// Copies the archive prefix (all local entries) verbatim, appends
/// the new members as stored entries, then writes a rebuilt central
/// directory: kept records byte-for-byte, replaced names dropped,
/// new records appended. Refuses ZIP64 / multi-disk archives.
enum TFZipAppender {
    static func add(entries: [(name: String, data: Data)], to ipa: URL) throws {
        let handle = try FileHandle(forReadingFrom: ipa)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        let tailLength = min(65_557, Int(fileSize))
        try handle.seek(toOffset: fileSize - UInt64(tailLength))
        let tail = try handle.read(upToCount: tailLength) ?? Data()
        guard let eocd = findEOCD(in: tail) else {
            throw TFError.malformed("SINF: 找不到 ZIP 中央目录")
        }
        func u16(_ at: Int) -> Int { Int(tail[at]) | Int(tail[at + 1]) << 8 }
        func u32(_ at: Int) -> UInt64 {
            UInt64(u16(at)) | UInt64(u16(at + 2)) << 16
        }
        let disk = u16(eocd + 4)
        let cdDisk = u16(eocd + 6)
        let count = u16(eocd + 10)
        let cdSize = u32(eocd + 12)
        let cdOffset = u32(eocd + 16)
        let commentLength = u16(eocd + 20)
        guard disk == 0, cdDisk == 0 else {
            throw TFError.malformed("SINF: 不支持多卷 ZIP")
        }
        guard count != 0xFFFF, cdSize != 0xFFFF_FFFF, cdOffset != 0xFFFF_FFFF else {
            throw TFError.malformed("SINF: ZIP64 归档暂不支持 SINF 拼接")
        }
        guard cdOffset + cdSize <= fileSize, cdSize <= 256 << 20 else {
            throw TFError.malformed("SINF: 中央目录偏移无效")
        }
        let comment = tail.subdata(in: (eocd + 22)..<(eocd + 22 + commentLength))

        try handle.seek(toOffset: cdOffset)
        let central = try handle.read(upToCount: Int(cdSize)) ?? Data()
        guard central.count == Int(cdSize) else {
            throw TFError.malformed("SINF: 中央目录截断")
        }
        let replaced = Set(entries.map { $0.name })
        var keptRecords: [Data] = []
        var cursor = 0
        while cursor + 46 <= central.count {
            guard central[cursor] == 0x50, central[cursor + 1] == 0x4B,
                  central[cursor + 2] == 0x01, central[cursor + 3] == 0x02 else {
                throw TFError.malformed("SINF: 中央目录记录损坏")
            }
            func c16(_ at: Int) -> Int { Int(central[at]) | Int(central[at + 1]) << 8 }
            let nameLength = c16(cursor + 28)
            let extraLength = c16(cursor + 30)
            let recordComment = c16(cursor + 32)
            let recordLength = 46 + nameLength + extraLength + recordComment
            guard cursor + recordLength <= central.count else {
                throw TFError.malformed("SINF: 中央目录记录截断")
            }
            let name = String(decoding: central.subdata(
                in: (cursor + 46)..<(cursor + 46 + nameLength)), as: UTF8.self)
            if !replaced.contains(name) {
                keptRecords.append(central.subdata(in: cursor..<(cursor + recordLength)))
            }
            cursor += recordLength
        }

        let temporary = ipa.deletingLastPathComponent()
            .appendingPathComponent(".sinf-" + UUID().uuidString + ".ipa")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw TFError.malformed("SINF: 无法创建临时归档")
        }
        do {
            let output = try FileHandle(forWritingTo: temporary)
            // 1) Copy every existing local entry verbatim.
            try handle.seek(toOffset: 0)
            var remaining = cdOffset
            while remaining > 0 {
                let chunk = try handle.read(upToCount: Int(min(remaining, 1 << 20))) ?? Data()
                guard !chunk.isEmpty else { throw TFError.malformed("SINF: 归档读取中断") }
                try output.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
            // 2) Append the new members as stored entries.
            var offset = cdOffset
            var newRecords: [Data] = []
            for entry in entries {
                let nameBytes = Data(entry.name.utf8)
                let crc = crc32(entry.data)
                var local = Data()
                local.appendLE(UInt32(0x0403_4B50))
                local.appendLE(UInt16(20))          // version needed
                local.appendLE(UInt16(0x0800))      // UTF-8 names
                local.appendLE(UInt16(0))           // stored
                local.appendLE(UInt16(0))           // mod time
                local.appendLE(UInt16(0x21))        // mod date 1980-01-01
                local.appendLE(crc)
                local.appendLE(UInt32(entry.data.count))
                local.appendLE(UInt32(entry.data.count))
                local.appendLE(UInt16(nameBytes.count))
                local.appendLE(UInt16(0))           // extra
                local.append(nameBytes)
                try output.write(contentsOf: local)
                try output.write(contentsOf: entry.data)

                var record = Data()
                record.appendLE(UInt32(0x0201_4B50))
                record.appendLE(UInt16(0x0314))     // made by: Unix, 2.0
                record.appendLE(UInt16(20))
                record.appendLE(UInt16(0x0800))
                record.appendLE(UInt16(0))
                record.appendLE(UInt16(0))
                record.appendLE(UInt16(0x21))
                record.appendLE(crc)
                record.appendLE(UInt32(entry.data.count))
                record.appendLE(UInt32(entry.data.count))
                record.appendLE(UInt16(nameBytes.count))
                record.appendLE(UInt16(0))          // extra
                record.appendLE(UInt16(0))          // comment
                record.appendLE(UInt16(0))          // disk start
                record.appendLE(UInt16(0))          // internal attrs
                record.appendLE(UInt32(0o100644) << 16)
                record.appendLE(UInt32(offset))
                record.append(nameBytes)
                newRecords.append(record)
                offset += UInt64(local.count + entry.data.count)
            }
            // 3) Rebuilt central directory + EOCD.
            let newCDOffset = offset
            var cdBytes: UInt64 = 0
            for record in keptRecords + newRecords {
                try output.write(contentsOf: record)
                cdBytes += UInt64(record.count)
            }
            let total = keptRecords.count + newRecords.count
            guard total < 0xFFFF, newCDOffset < 0xFFFF_FFFF, cdBytes < 0xFFFF_FFFF else {
                throw TFError.malformed("SINF: 拼接后归档超出 ZIP32 范围")
            }
            var eocdRecord = Data()
            eocdRecord.appendLE(UInt32(0x0605_4B50))
            eocdRecord.appendLE(UInt16(0))
            eocdRecord.appendLE(UInt16(0))
            eocdRecord.appendLE(UInt16(total))
            eocdRecord.appendLE(UInt16(total))
            eocdRecord.appendLE(UInt32(cdBytes))
            eocdRecord.appendLE(UInt32(newCDOffset))
            eocdRecord.appendLE(UInt16(comment.count))
            eocdRecord.append(comment)
            try output.write(contentsOf: eocdRecord)
            try output.close()
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
        try FileManager.default.removeItem(at: ipa)
        try FileManager.default.moveItem(at: temporary, to: ipa)
    }

    private static func findEOCD(in tail: Data) -> Int? {
        guard tail.count >= 22 else { return nil }
        var index = tail.count - 22
        while index >= 0 {
            if tail[index] == 0x50, tail[index + 1] == 0x4B,
               tail[index + 2] == 0x05, tail[index + 3] == 0x06 {
                let commentLength = Int(tail[index + 20]) | Int(tail[index + 21]) << 8
                if index + 22 + commentLength == tail.count {
                    return index
                }
            }
            index -= 1
        }
        return nil
    }

    private static let crcTable: [UInt32] = (0..<256).map { seed in
        var value = UInt32(seed)
        for _ in 0..<8 {
            value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
        }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
