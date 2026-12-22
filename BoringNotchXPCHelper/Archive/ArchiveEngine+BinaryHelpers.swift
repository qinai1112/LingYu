import Compression
import CryptoKit
import Foundation

extension ArchiveEngine {
    // MARK: - Encoding, CRC32 & ZIP Binary Helpers

    static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func crc32Update(_ crc: UInt32, data: Data) -> UInt32 {
        var c = crc
        for b in data {
            let idx = Int((c ^ UInt32(b)) & 0xFF)
            c = crc32Table[idx] ^ (c >> 8)
        }
        return c
    }

    static func isValidUTF8(_ data: Data) -> Bool {
        String(data: data, encoding: .utf8) != nil
    }

    static func detectLegacyStringEncoding(samples: [Data]) -> String.Encoding? {
        guard !samples.isEmpty else { return nil }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let shiftJIS = String.Encoding.shiftJIS
        let eucKR = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))

        for enc in [gb18030, shiftJIS, eucKR] {
            if samples.allSatisfy({ String(data: $0, encoding: enc) != nil }) {
                return enc
            }
        }
        return gb18030
    }

    static func isJunkName(_ name: String) -> Bool {
        if junkExactNames.contains(name) { return true }
        if name.hasPrefix("._") { return true }
        return false
    }

    static func isIgnoredExtractedPath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        if components.isEmpty { return true }
        if components[0] == "__MACOSX" { return true }
        if let last = components.last, isJunkName(last) { return true }
        return false
    }

    static func isAlreadyCompressedExtension(_ ext: String) -> Bool {
        let set: Set<String> = [
            "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif",
            "mp4", "mov", "mkv", "avi", "webm", "m4v",
            "mp3", "m4a", "aac", "ogg", "opus", "flac",
            "zip", "7z", "rar", "gz", "bz2", "xz", "zst", "dmg", "docx", "xlsx", "pptx", "pdf"
        ]
        return set.contains(ext)
    }

    static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2026))
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0)) / 2
        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    static func appendLE16(_ data: inout Data, _ val: UInt16) {
        var v = val.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    static func appendLE32(_ data: inout Data, _ val: UInt32) {
        var v = val.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    static func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    static func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    static func makeZipLocalHeader(
        nameData: Data,
        method: UInt16,
        dosTime: UInt16,
        dosDate: UInt16,
        crc32: UInt32,
        compSize: UInt32,
        uncompSize: UInt32
    ) -> Data {
        var d = Data(capacity: 30 + nameData.count)
        appendLE32(&d, 0x04034b50) // Local File Header signature
        appendLE16(&d, 20)         // Version needed (2.0)
        appendLE16(&d, 0x0800)     // Bit 11 = UTF-8 filename flag
        appendLE16(&d, method)
        appendLE16(&d, dosTime)
        appendLE16(&d, dosDate)
        appendLE32(&d, crc32)
        appendLE32(&d, compSize)
        appendLE32(&d, uncompSize)
        appendLE16(&d, UInt16(nameData.count))
        appendLE16(&d, 0)          // Extra length
        d.append(nameData)
        return d
    }

    static func makeZipCentralHeader(
        nameData: Data,
        method: UInt16,
        dosTime: UInt16,
        dosDate: UInt16,
        crc32: UInt32,
        compSize: UInt32,
        uncompSize: UInt32,
        externalAttr: UInt32,
        localHeaderOffset: UInt32
    ) -> Data {
        var d = Data(capacity: 46 + nameData.count)
        appendLE32(&d, 0x02014b50) // Central Directory Header signature
        appendLE16(&d, 0x031E)     // Version made by: Unix (3) + ZIP 3.0
        appendLE16(&d, 20)         // Version needed
        appendLE16(&d, 0x0800)     // Bit 11 = UTF-8
        appendLE16(&d, method)
        appendLE16(&d, dosTime)
        appendLE16(&d, dosDate)
        appendLE32(&d, crc32)
        appendLE32(&d, compSize)
        appendLE32(&d, uncompSize)
        appendLE16(&d, UInt16(nameData.count))
        appendLE16(&d, 0)          // Extra
        appendLE16(&d, 0)          // Comment
        appendLE16(&d, 0)          // Disk start
        appendLE16(&d, 0)          // Internal attrs
        appendLE32(&d, externalAttr)
        appendLE32(&d, localHeaderOffset)
        d.append(nameData)
        return d
    }

    static func makeZipEOCD(entryCount: UInt16, centralDirSize: UInt32, centralDirOffset: UInt32) -> Data {
        var d = Data(capacity: 22)
        appendLE32(&d, 0x06054b50)
        appendLE16(&d, 0)
        appendLE16(&d, 0)
        appendLE16(&d, entryCount)
        appendLE16(&d, entryCount)
        appendLE32(&d, centralDirSize)
        appendLE32(&d, centralDirOffset)
        appendLE16(&d, 0)
        return d
    }

    // MARK: - Path & Size Utilities

    static func uniqueDestinationURL(in dir: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var candidate = dir.appendingPathComponent("\(baseName)\(suffix)")
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName) (\(idx))\(suffix)")
            idx += 1
        }
        return candidate
    }

    static func uniqueDirectoryURL(in dir: URL, baseName: String) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(baseName, isDirectory: true)
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName) (\(idx))", isDirectory: true)
            idx += 1
        }
        return candidate
    }

    static func uniqueArchiveBaseName(in dir: URL, baseName: String, ext: String, isSplit: Bool) -> String {
        let fm = FileManager.default
        let checkName: (String) -> Bool = { stem in
            let single = dir.appendingPathComponent("\(stem).\(ext)").path
            let vol1 = dir.appendingPathComponent("\(stem).\(ext).001").path
            return fm.fileExists(atPath: single) || (isSplit && fm.fileExists(atPath: vol1))
        }
        if !checkName(baseName) { return baseName }
        var idx = 2
        while checkName("\(baseName) (\(idx))") {
            idx += 1
        }
        return "\(baseName) (\(idx))"
    }

    func computeTotalSize(paths: [String]) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for p in paths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                total += Self.computeDirectorySize(atPath: p, limitFiles: 20_000)
            } else {
                total += ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0
            }
        }
        return total
    }

    static func computeDirectorySize(atPath path: String, limitFiles: Int) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        var seen = 0
        if let enumerator = fm.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                if seen >= limitFiles { break }
                if let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                   vals.isRegularFile == true {
                    total += Int64(vals.fileSize ?? 0)
                    seen += 1
                }
            }
        }
        return total
    }

    static func countItems(atPath path: String) -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return 1 }
        var count = 0
        if let enumerator = fm.enumerator(atPath: path) {
            while enumerator.nextObject() != nil {
                count += 1
                if count >= 50000 { break }
            }
        }
        return max(1, count)
    }

    static func encodeJSON(_ obj: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }
}
