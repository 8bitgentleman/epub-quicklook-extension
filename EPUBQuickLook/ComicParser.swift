//
//  ComicParser.swift
//  EPUBQuickLook
//
//  .cbz is a zip of page images, optionally with a ComicInfo.xml. The first page is the cover.
//

import Foundation
import ZIPFoundation

enum ComicParser {
    private static let imageExtensions: [String: String] = [
        "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif", "webp": "image/webp"
    ]

    static func parseMetadata(at url: URL) throws -> EPUBMetadata {
        guard let archive = Archive(url: url, accessMode: .read) else { throw EPUBParseError.unreadable }

        let pages = archive
            .filter { entry in
                entry.type == .file && !entry.path.contains("__MACOSX")
                    && imageExtensions[(entry.path as NSString).pathExtension.lowercased()] != nil
            }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        var meta = EPUBMetadata()
        meta.title = url.deletingPathExtension().lastPathComponent
        meta.format = "CBZ"
        meta.sectionCount = pages.count
        meta.sectionLabel = "pages"

        if let first = pages.first {
            var data = Data()
            _ = try? archive.extract(first) { data.append($0) }
            if !data.isEmpty {
                meta.coverData = data
                meta.coverMime = imageExtensions[(first.path as NSString).pathExtension.lowercased()]
            }
        }

        if let info = archive.first(where: { ($0.path as NSString).lastPathComponent.lowercased() == "comicinfo.xml" }) {
            var data = Data()
            _ = try? archive.extract(info) { data.append($0) }
            if let doc = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]) {
                func value(_ name: String) -> String? {
                    let s = (try? doc.nodes(forXPath: "/ComicInfo/\(name)"))?.first?.stringValue?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return (s?.isEmpty ?? true) ? nil : s
                }
                if let t = value("Title") { meta.title = t }
                meta.series = value("Series")
                meta.seriesIndex = value("Number")
                meta.authors = ["Writer", "Penciller"].compactMap { value($0) }
                    .flatMap { $0.components(separatedBy: ",") }
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                var seen = Set<String>()
                meta.authors = meta.authors.filter { seen.insert($0).inserted }
                meta.publisher = value("Publisher")
                meta.language = value("LanguageISO")
                meta.summary = value("Summary")
                if let g = value("Genre") { meta.subjects = g.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
                if let y = value("Year") {
                    let m = Int(value("Month") ?? "")
                    meta.date = m.flatMap { (1...12).contains($0) ? DateFormatter().monthSymbols[$0 - 1] + " " + y : nil } ?? y
                }
            }
        }
        return meta
    }
}
