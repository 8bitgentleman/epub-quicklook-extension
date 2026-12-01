//
//  MOBIParser.swift
//  EPUBQuickLook
//
//  Reads the PalmDB + MOBI header + EXTH metadata block of .mobi/.azw/.azw3/.prc files.
//  Only the header records and the cover image record are read.
//

import Foundation

enum MOBIParser {
    static func parseMetadata(at url: URL) throws -> EPUBMetadata {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }

        // PalmDB header: 78 bytes, record count at 76, then 8 bytes per record entry.
        guard let head = try file.read(upToCount: 78 + 8 * 4096), head.count >= 86,
              String(data: head.subdata(in: 60..<68), encoding: .ascii) == "BOOKMOBI" else {
            throw EPUBParseError.unreadable
        }
        let recordCount = Int(head.be16(76))
        guard recordCount > 1, head.count >= 78 + 8 * recordCount else { throw EPUBParseError.malformed }
        let offsets = (0..<recordCount).map { Int(head.be32(78 + 8 * $0)) }
        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0

        func record(_ i: Int, maxBytes: Int = 16 * 1024 * 1024) throws -> Data {
            let start = offsets[i]
            let end = i + 1 < offsets.count ? offsets[i + 1] : fileSize
            guard end > start, end - start <= maxBytes else { throw EPUBParseError.malformed }
            try file.seek(toOffset: UInt64(start))
            guard let d = try file.read(upToCount: end - start), d.count == end - start else {
                throw EPUBParseError.malformed
            }
            return d
        }

        let rec0 = try record(0, maxBytes: 4 * 1024 * 1024)
        guard rec0.count > 0x84, String(data: rec0.subdata(in: 0x10..<0x14), encoding: .ascii) == "MOBI" else {
            throw EPUBParseError.malformed
        }
        let headerLength = Int(rec0.be32(0x14))
        let encoding: String.Encoding = rec0.be32(0x1C) == 65001 ? .utf8 : .windowsCP1252
        let firstImage = Int(rec0.be32(0x6C))
        let exthFlags = rec0.be32(0x80)

        var meta = EPUBMetadata()

        // Full name from the MOBI header (fallback when EXTH has no title).
        let nameOffset = Int(rec0.be32(0x58)), nameLength = Int(rec0.be32(0x5C))
        if nameOffset > 0, nameLength > 0, nameOffset + nameLength <= rec0.count {
            meta.title = String(data: rec0.subdata(in: nameOffset..<nameOffset + nameLength), encoding: encoding)
        }

        var coverOffset: Int?
        var thumbFallback: Int?
        let exthStart = 0x10 + headerLength
        if exthFlags & 0x40 != 0, exthStart + 12 <= rec0.count,
           String(data: rec0.subdata(in: exthStart..<exthStart + 4), encoding: .ascii) == "EXTH" {
            let count = Int(rec0.be32(exthStart + 8))
            var pos = exthStart + 12
            for _ in 0..<count {
                guard pos + 8 <= rec0.count else { break }
                let type = Int(rec0.be32(pos)), len = Int(rec0.be32(pos + 4))
                guard len >= 8, pos + len <= rec0.count else { break }
                let payload = rec0.subdata(in: pos + 8..<pos + len)
                let text = String(data: payload, encoding: encoding)?.trimmingCharacters(in: .whitespacesAndNewlines)
                switch type {
                case 100: if let t = text, !t.isEmpty { meta.authors.append(t) }
                case 101: meta.publisher = text
                case 103: meta.summary = text.map(Self.stripHTML).flatMap { $0.isEmpty ? nil : $0 }
                case 104: if meta.identifier == nil { meta.identifier = text }
                case 105: if let t = text, !t.isEmpty { meta.subjects.append(t) }
                case 106: meta.date = text.map { EPUBParser.prettyDate($0) }
                case 201 where payload.count == 4: coverOffset = Int(payload.be32(0))
                case 202 where payload.count == 4: thumbFallback = Int(payload.be32(0))
                case 503: if let t = text, !t.isEmpty { meta.title = t }
                case 524: meta.language = text
                default: break
                }
                pos += len
            }
        }

        if firstImage > 0, firstImage < recordCount {
            let idx = firstImage + (coverOffset ?? thumbFallback ?? 0)
            if idx < recordCount, let img = try? record(idx), let mime = Self.imageMime(img) {
                meta.coverData = img
                meta.coverMime = mime
            }
        }

        meta.fileSize = Int64(fileSize)
        meta.format = (url.pathExtension.lowercased() == "azw3") ? "AZW3" : "MOBI"
        return meta
    }

    private static func imageMime(_ d: Data) -> String? {
        let b = [UInt8](d.prefix(4))
        if b.starts(with: [0xFF, 0xD8]) { return "image/jpeg" }
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        return nil
    }

    private static func stripHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "(?i)<\\s*br\\s*/?>|</\\s*p\\s*>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Data {
    /// Big-endian reads that stay in bounds relative to the data's own start index.
    func be16(_ o: Int) -> UInt16 {
        guard o >= 0, o + 2 <= count else { return 0 }
        return UInt16(self[startIndex + o]) << 8 | UInt16(self[startIndex + o + 1])
    }

    func be32(_ o: Int) -> UInt32 {
        guard o >= 0, o + 4 <= count else { return 0 }
        return (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(self[startIndex + o + $1]) }
    }
}
