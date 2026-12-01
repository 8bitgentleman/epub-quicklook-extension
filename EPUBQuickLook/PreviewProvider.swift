//  PreviewProvider.swift
//  EPUBQuickLook

import AppKit
import WebKit
import QuickLookUI
import os.log

final class PreviewProvider: NSViewController, QLPreviewingController, WKNavigationDelegate {
    private var webView: WKWebView!
    private var pendingCompletion: ((Error?) -> Void)?
    private let log = OSLog(subsystem: "EPUBQuickLook", category: "Preview")

    // Landscape, like other Quick Look previews.
    private static let previewSize = NSSize(width: 860, height: 480)

    override func loadView() {
        let cfg = WKWebViewConfiguration()
        // The card is static HTML built from untrusted EPUB metadata; no script needed.
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        cfg.websiteDataStore = .nonPersistent()

        let wv = WKWebView(frame: NSRect(origin: .zero, size: Self.previewSize), configuration: cfg)
        wv.navigationDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        self.webView = wv

        let root = NSView(frame: NSRect(origin: .zero, size: Self.previewSize))
        root.addSubview(wv)
        wv.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            wv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            wv.topAnchor.constraint(equalTo: root.topAnchor),
            wv.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        self.view = root
        self.preferredContentSize = Self.previewSize
    }

    // Quick Look entry point
    func preparePreviewOfFile(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        os_log("preparePreviewOfFile called for %{public}@", log: log, type: .info, url.path)
        _ = self.view

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }

            let html: String
            do {
                let meta = try EPUBParser().parseMetadata(at: url)
                html = PreviewHTML.card(for: meta, fallbackTitle: url.deletingPathExtension().lastPathComponent)
            } catch {
                os_log("EPUB error: %{public}@", log: self?.log ?? .default, type: .error, error.localizedDescription)
                html = PreviewHTML.error(error.localizedDescription)
            }

            DispatchQueue.main.async {
                guard let self else { completionHandler(nil); return }
                // Finish the Quick Look request only once the page has rendered, so the
                // panel never shows an empty frame.
                self.pendingCompletion = completionHandler
                self.webView.loadHTMLString(html, baseURL: nil)
            }
        }
    }

    private func finish() {
        pendingCompletion?(nil)
        pendingCompletion = nil
    }

    // Our page is static; the only navigation we allow is handing a clicked http(s) link to the default browser.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .linkActivated {
            if let url = navigationAction.request.url, ["http", "https"].contains(url.scheme?.lowercased()) {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
}

private enum PreviewHTML {
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func card(for m: EPUBMetadata, fallbackTitle: String) -> String {
        let title = escape(m.title ?? fallbackTitle)

        let cover: String
        if let data = m.coverData, let mime = m.coverMime {
            cover = "<img class=\"cover\" src=\"data:\(escape(mime));base64,\(data.base64EncodedString())\">"
        } else {
            cover = "<div class=\"cover placeholder\">\(title)</div>"
        }

        var rows = ""
        func row(_ label: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            rows += "<dt>\(escape(label))</dt><dd>\(escape(value))</dd>"
        }
        if let series = m.series {
            row("Series", m.seriesIndex.map { "\(series) #\($0)" } ?? series)
        }
        if let r = m.rating, r > 0 {
            row("Rating", String(repeating: "★", count: r) + String(repeating: "☆", count: max(0, 5 - r)))
        }
        row("Publisher", m.publisher)
        row("Published", m.date)
        row("Language", m.language.flatMap { Locale.current.localizedString(forIdentifier: $0) ?? $0 })
        for field in m.customFields where !["Rating", "Series"].contains(field.label) {
            row(field.label, field.value)
        }
        if !m.subjects.isEmpty {
            let shown = m.subjects.prefix(12).map { "<span class=\"chip\">\(escape($0))</span>" }.joined()
            let more = m.subjects.count > 12 ? "<span class=\"chip more\">+\(m.subjects.count - 12)</span>" : ""
            rows += "<dt>Tags</dt><dd class=\"chips\">\(shown)\(more)</dd>"
        }
        var fileBits: [String] = []
        if let f = m.format { fileBits.append(f) }
        if let size = m.fileSize { fileBits.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        if let n = m.sectionCount { fileBits.append("\(n) \(m.sectionLabel)") }
        row("File", fileBits.joined(separator: " · "))
        if let id = m.identifier, let url = URL(string: id), ["http", "https"].contains(url.scheme?.lowercased()) {
            rows += "<dt>Identifier</dt><dd><a href=\"\(escape(url.absoluteString))\">\(escape(id))</a></dd>"
        } else {
            row("Identifier", m.identifier)
        }

        let authors = m.authors.isEmpty ? "" : "<div class=\"author\">\(escape(m.authors.joined(separator: ", ")))</div>"

        let summary: String
        if let s = m.summary {
            let paras = s.components(separatedBy: "\n\n")
                .map { "<p>\(escape($0).replacingOccurrences(of: "\n", with: "<br>"))</p>" }
                .joined()
            summary = "<div class=\"summary\">\(paras)</div>"
        } else {
            summary = "<div class=\"summary none\">No description in this book.</div>"
        }

        return page("""
        <div class="card">
          \(cover)
          <div class="info">
            <h1>\(title)</h1>
            \(authors)
            <dl>\(rows)</dl>
            \(summary)
          </div>
        </div>
        """)
    }

    static func error(_ message: String) -> String {
        page("<div class=\"err\"><h1>EPUB Quick Look Error</h1><p>\(escape(message))</p></div>")
    }

    private static func page(_ body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: light dark; }
        * { box-sizing: border-box; }
        html, body { height: 100%; margin: 0; }
        body { font: -apple-system-body; font-size: 13px; line-height: 1.5; overflow: hidden; }
        .card { display: flex; gap: 28px; height: 100%; padding: 24px; }
        .cover { flex: 0 0 auto; height: 100%; max-width: 40%; object-fit: contain; object-position: left top;
                 border-radius: 4px; box-shadow: 0 2px 12px rgba(0,0,0,.35); align-self: flex-start; }
        .cover.placeholder { width: 240px; display: flex; align-items: center; justify-content: center; text-align: center;
                 padding: 16px; font-weight: 600; background: rgba(128,128,128,.2); box-shadow: none; }
        .info { flex: 1; min-width: 0; display: flex; flex-direction: column; }
        h1 { font-size: 24px; line-height: 1.2; margin: 0 0 4px; }
        .author { font-size: 15px; opacity: .75; margin-bottom: 14px; }
        dl { display: grid; grid-template-columns: max-content 1fr; gap: 3px 14px; margin: 0 0 14px; }
        dt { opacity: .55; }
        dd { margin: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
        dd.chips { white-space: normal; overflow: visible; display: flex; flex-wrap: wrap; gap: 4px; }
        .chip { font-size: 11px; line-height: 1; padding: 3px 8px; border-radius: 9px; background: rgba(128,128,128,.22); }
        .chip.more { opacity: .6; }
        .summary { flex: 1; min-height: 0; overflow-y: auto; padding-top: 12px;
                   border-top: 1px solid rgba(128,128,128,.3); }
        .summary p { margin: 0 0 .7em; }
        a { color: -apple-system-blue; text-decoration: none; }
        a:hover { text-decoration: underline; }
        .none { opacity: .5; font-style: italic; }
        .err { padding: 24px; }
        </style></head><body>\(body)</body></html>
        """
    }
}
