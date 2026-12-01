//
//  EPUBParser.swift
//  EPUBQuickLook
//
//  Reads only what the preview card needs (container.xml, the OPF, the cover
//  image) straight out of the zip or package directory. Nothing is unpacked to disk.
//

import Foundation
import ZIPFoundation

struct EPUBMetadata {
    var title: String?
    var authors: [String] = []
    var publisher: String?
    var date: String?
    var language: String?
    var subjects: [String] = []
    var identifier: String?
    var series: String?
    var seriesIndex: String?
    var rating: Int?          // 0-5 stars
    var summary: String?
    var format: String?               // EPUB / MOBI / AZW3 / CBZ
    var fileSize: Int64?
    var sectionCount: Int?            // spine items (EPUB) or pages (CBZ)
    var sectionLabel: String = "chapters"
    var customFields: [(label: String, value: String)] = []   // calibre custom columns
    var coverData: Data?
    var coverMime: String?
}

enum EPUBParseError: Error, LocalizedError {
    case unreadable, containerNotFound, opfNotFound, malformed

    var errorDescription: String? {
        switch self {
        case .unreadable: return "The file could not be opened as an EPUB."
        case .containerNotFound: return "META-INF/container.xml is missing."
        case .opfNotFound: return "The package (.opf) file is missing."
        case .malformed: return "The package file is malformed."
        }
    }
}

/// Random-access reader over a zipped .epub or an Apple package-style .epub directory.
private protocol EPUBSource {
    func data(at path: String) -> Data?
    func firstPath(withExtension ext: String) -> String?
}

private struct DirectorySource: EPUBSource {
    let root: URL

    func data(at path: String) -> Data? {
        try? Data(contentsOf: root.appendingPathComponent(path))
    }

    func firstPath(withExtension ext: String) -> String? {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in e where url.pathExtension.lowercased() == ext {
            return String(url.path.dropFirst(root.path.count + 1))
        }
        return nil
    }
}

private struct ZipSource: EPUBSource {
    let archive: Archive

    func data(at path: String) -> Data? {
        guard let entry = archive[path] else { return nil }
        return archive.boundedData(of: entry)
    }

    func firstPath(withExtension ext: String) -> String? {
        archive.first { $0.type == .file && ($0.path as NSString).pathExtension.lowercased() == ext }?.path
    }
}

final class EPUBParser {
    /// Picks a reader by file extension; anything else is treated as an EPUB.
    func parseMetadata(at url: URL) throws -> EPUBMetadata {
        var meta: EPUBMetadata
        switch url.pathExtension.lowercased() {
        case "mobi", "azw", "azw3", "prc": meta = try MOBIParser.parseMetadata(at: url)
        case "cbz": meta = try ComicParser.parseMetadata(at: url)
        default: meta = try parseEPUB(at: url)
        }
        if meta.fileSize == nil {
            meta.fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        }
        return meta
    }

    private func parseEPUB(at epubURL: URL) throws -> EPUBMetadata {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: epubURL.path, isDirectory: &isDir)

        let source: EPUBSource
        if exists, isDir.boolValue {
            source = DirectorySource(root: epubURL)
        } else {
            guard let archive = Archive(url: epubURL, accessMode: .read) else { throw EPUBParseError.unreadable }
            source = ZipSource(archive: archive)
        }

        let opfPath = try locateOPF(in: source)
        guard let opfData = source.data(at: opfPath) else { throw EPUBParseError.opfNotFound }
        guard let opf = try? XMLDocument(data: opfData, options: [.nodeLoadExternalEntitiesNever]) else {
            throw EPUBParseError.malformed
        }

        var meta = EPUBMetadata()
        meta.title = first(opf, "title")
        meta.authors = all(opf, "creator")
        meta.publisher = first(opf, "publisher")
        meta.date = first(opf, "date").map(Self.prettyDate)
        meta.language = first(opf, "language")
        meta.subjects = all(opf, "subject")
        let ids = all(opf, "identifier")
        meta.identifier = ids.first { $0.lowercased().contains("isbn") || $0.filter(\.isNumber).count >= 10 && !$0.contains("-") }
            ?? ids.first { !$0.lowercased().hasPrefix("calibre:") && !$0.lowercased().hasPrefix("uuid:") && !$0.lowercased().hasPrefix("urn:uuid:") }
            ?? ids.first { !$0.lowercased().hasPrefix("calibre:") }
        applySeriesAndRating(from: opf, to: &meta)
        meta.customFields = Self.calibreCustomFields(in: opf)
        meta.format = "EPUB"
        let spine = (try? opf.nodes(forXPath: "//*[local-name()='spine']/*[local-name()='itemref']")) ?? []
        meta.sectionCount = spine.isEmpty ? nil : spine.count
        meta.summary = first(opf, "description").map(Self.htmlToText).flatMap { $0.isEmpty ? nil : $0 }

        if let cover = coverHref(in: opf) {
            let full = Self.resolve(cover.href, relativeTo: opfPath)
            if let data = source.data(at: full) {
                meta.coverData = data
                let declared = cover.mime?.lowercased() ?? ""
                // media-type comes from the book; only ever pass a known image type downstream.
                meta.coverMime = Self.allowedImageTypes.contains(declared) ? declared : Self.mime(forPath: full)
            }
        }
        return meta
    }

    // MARK: - Package lookup

    private func locateOPF(in source: EPUBSource) throws -> String {
        if let data = source.data(at: "META-INF/container.xml"),
           let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
           let node = (try? doc.nodes(forXPath: "//*[local-name()='rootfile']/@full-path"))?.first,
           let path = node.stringValue, !path.isEmpty {
            return path.removingPercentEncoding ?? path
        }
        // Odd packages without a usable container.xml.
        if let path = source.firstPath(withExtension: "opf") { return path }
        throw EPUBParseError.containerNotFound
    }

    /// calibre writes `calibre:series`, `calibre:series_index`, `calibre:rating` (0-10);
    /// EPUB 3 uses belongs-to-collection with a group-position refinement.
    private func applySeriesAndRating(from opf: XMLDocument, to meta: inout EPUBMetadata) {
        let metas = ((try? opf.nodes(forXPath: "//*[local-name()='metadata']/*[local-name()='meta']")) as? [XMLElement]) ?? []
        func named(_ n: String) -> String? {
            metas.first { $0.attribute(forName: "name")?.stringValue == n }?
                .attribute(forName: "content")?.stringValue
        }
        if let series = named("calibre:series") {
            meta.series = series
            meta.seriesIndex = named("calibre:series_index")
        } else if let coll = metas.first(where: { $0.attribute(forName: "property")?.stringValue == "belongs-to-collection" }),
                  let name = coll.stringValue, !name.isEmpty {
            meta.series = name
            if let id = coll.attribute(forName: "id")?.stringValue {
                meta.seriesIndex = metas.first {
                    $0.attribute(forName: "refines")?.stringValue == "#\(id)"
                        && $0.attribute(forName: "property")?.stringValue == "group-position"
                }?.stringValue
            }
        }
        if let idx = meta.seriesIndex, let d = Double(idx) {
            meta.seriesIndex = d == d.rounded() ? String(Int(d)) : String(d)
        }
        if let r = named("calibre:rating"), let d = Double(r), d > 0 {
            meta.rating = Int((d / 2).rounded())
        }
    }

    /// calibre custom columns, either one `<meta name="calibre:user_metadata:#col" content="{json}">`
    /// per column (EPUB 2) or one `<meta property="calibre:user_metadata">{"#col": {...}}</meta>` (EPUB 3).
    private static func calibreCustomFields(in opf: XMLDocument) -> [(label: String, value: String)] {
        let metas = ((try? opf.nodes(forXPath: "//*[local-name()='metadata']/*[local-name()='meta']")) as? [XMLElement]) ?? []
        var columns: [(key: String, def: [String: Any])] = []

        func parse(_ json: String) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
        for m in metas {
            if let name = m.attribute(forName: "name")?.stringValue, name.hasPrefix("calibre:user_metadata:"),
               let content = m.attribute(forName: "content")?.stringValue, let def = parse(content) {
                columns.append((String(name.dropFirst("calibre:user_metadata:".count)), def))
            } else if m.attribute(forName: "property")?.stringValue == "calibre:user_metadata",
                      let text = m.stringValue, let all = parse(text) {
                for (key, value) in all.sorted(by: { $0.key < $1.key }) {
                    if let def = value as? [String: Any] { columns.append((key, def)) }
                }
            }
        }

        var out: [(String, String)] = []
        for (_, def) in columns {
            guard let label = def["name"] as? String, let type = def["datatype"] as? String,
                  !["comments", "composite", "series"].contains(type),
                  let raw = def["#value#"], !(raw is NSNull) else { continue }
            var text: String
            switch raw {
            case let b as Bool where type == "bool": text = b ? "Yes" : "No"
            case let list as [Any]: text = list.map { "\($0)" }.joined(separator: ", ")
            case let n as NSNumber: text = type == "float" ? "\(n)" : "\(n.intValue)"
            case let str as String where type == "datetime": text = prettyDate(str)
            default: text = "\(raw)"
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append((label, text)) }
        }
        return out
    }

    private func first(_ doc: XMLDocument, _ name: String) -> String? {
        all(doc, name).first
    }

    private func all(_ doc: XMLDocument, _ name: String) -> [String] {
        let nodes = (try? doc.nodes(forXPath: "//*[local-name()='metadata']/*[local-name()='\(name)']")) ?? []
        return nodes
            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func coverHref(in opf: XMLDocument) -> (href: String, mime: String?)? {
        let items = ((try? opf.nodes(forXPath: "//*[local-name()='manifest']/*[local-name()='item']")) as? [XMLElement]) ?? []

        func attr(_ e: XMLElement, _ n: String) -> String? { e.attribute(forName: n)?.stringValue }
        func isImage(_ e: XMLElement) -> Bool { attr(e, "media-type")?.hasPrefix("image/") ?? false }
        func result(_ e: XMLElement) -> (String, String?)? {
            attr(e, "href").map { ($0, attr(e, "media-type")) }
        }

        // EPUB 3: properties="cover-image"
        if let e = items.first(where: { (attr($0, "properties") ?? "").split(separator: " ").contains("cover-image") }),
           let r = result(e) { return r }

        // EPUB 2: <meta name="cover" content="manifest-id"/>
        let metas = ((try? opf.nodes(forXPath: "//*[local-name()='metadata']/*[local-name()='meta']")) as? [XMLElement]) ?? []
        if let id = metas.first(where: { attr($0, "name") == "cover" }).flatMap({ attr($0, "content") }),
           let e = items.first(where: { attr($0, "id") == id }), isImage(e),
           let r = result(e) { return r }

        // Last resort: an image whose id or href says "cover".
        if let e = items.first(where: {
            isImage($0) && ((attr($0, "id") ?? "") + (attr($0, "href") ?? "")).lowercased().contains("cover")
        }), let r = result(e) { return r }

        return nil
    }

    // MARK: - Helpers

    /// OPF hrefs are percent-encoded URL references relative to the OPF's folder.
    private static func resolve(_ href: String, relativeTo opfPath: String) -> String {
        let hrefPath = String(href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        let decoded = hrefPath.removingPercentEncoding ?? hrefPath
        var parts = opfPath.split(separator: "/").dropLast().map(String.init)
        for comp in decoded.split(separator: "/") {
            switch comp {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(comp))
            }
        }
        return parts.joined(separator: "/")
    }

    private static let allowedImageTypes: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp", "image/svg+xml"]

    private static func mime(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        default: return "image/jpeg"
        }
    }

    static func prettyDate(_ raw: String) -> String {
        // dc:date is ISO 8601 or just a year; show only a recognisable date.
        let day = String(raw.prefix(10))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        if day.count == 10, let d = f.date(from: day) {
            let out = DateFormatter()
            out.dateStyle = .long
            out.timeStyle = .none
            return out.string(from: d)
        }
        return raw
    }

    /// dc:description is often escaped or raw HTML. Reduce it to plain paragraphs.
    private static func htmlToText(_ html: String) -> String {
        var s = html
        s = s.replacingOccurrences(of: "(?i)<\\s*br\\s*/?>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)</\\s*(p|div|li|h[1-6])\\s*>", with: "\n\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, char) in [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s*\\n\\s*\\n\\s*", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension Archive {
    /// Extracts an entry into memory, refusing anything over `limit` bytes. Checks both the declared
    /// size and the bytes actually produced, so a zip bomb with a lying header can't exhaust memory.
    func boundedData(of entry: Entry, limit: Int = 16 * 1024 * 1024) -> Data? {
        guard entry.uncompressedSize <= UInt64(limit) else { return nil }
        struct TooLarge: Error {}
        var out = Data()
        do {
            _ = try extract(entry) { chunk in
                out.append(chunk)
                if out.count > limit { throw TooLarge() }
            }
        } catch {
            return nil
        }
        return out
    }
}
