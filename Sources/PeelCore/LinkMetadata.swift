import Foundation

/// Metadata extracted from a web page for displaying compact link blocks in
/// messages: the honest hostname, a shortened page title, and an optional
/// favicon URL. Pure logic, no networking.
public struct LinkMetadata: Equatable, Sendable {
    public let host: String
    public let title: String?
    public let faviconURL: URL?

    public init(host: String, title: String?, faviconURL: URL?) {
        self.host = host
        self.title = title
        self.faviconURL = faviconURL
    }

    /// Honest host name for `url`, never disguised by non-ASCII look-alikes.
    public static func displayHost(for url: URL) -> String {
        MessageMarkup.destination(of: url) ?? url.host ?? url.absoluteString
    }

    /// Shortened path (and query, if short) used as a fallback label before a
    /// page title arrives or when a site has none. Nil for a bare root `/`.
    public static func fallbackPath(for url: URL, limit: Int = 36) -> String? {
        guard WebPage.address(url) != nil else { return nil }
        var combined = url.path
        if let query = url.query, !query.isEmpty {
            combined += "?\(query)"
        }
        let trimmed = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return nil }
        let cleaned = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        guard !cleaned.isEmpty else { return nil }
        return shortenedTitle(cleaned, limit: limit)
    }

    /// Collapses whitespace and truncates `text` to `limit` characters with an
    /// ellipsis when longer.
    public static func shortenedTitle(_ text: String, limit: Int = 48) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > limit, limit > 1 else { return collapsed }
        let cut = collapsed.index(collapsed.startIndex, offsetBy: limit - 1)
        let prefix = String(collapsed[..<cut]).trimmingCharacters(in: .whitespaces)
        return prefix + "…"
    }

    /// Default `/favicon.ico` address for a web URL, or nil for non-web URLs.
    public static func defaultFaviconURL(for url: URL) -> URL? {
        guard let web = WebPage.address(url),
              var parts = URLComponents(url: web, resolvingAgainstBaseURL: false)
        else { return nil }
        parts.path = "/favicon.ico"
        parts.query = nil
        parts.fragment = nil
        return parts.url.flatMap(WebPage.address)
    }

    /// Extracts page title and favicon URL from the start of an HTML document,
    /// which may be cut anywhere. Falls back to `/favicon.ico` when no
    /// `<link rel="icon">` is declared.
    public static func parse(page: Data, baseURL: URL) -> LinkMetadata {
        // Up to the last whole tag: a page cut anywhere then costs no more to
        // read than a whole one, and is not taken for Latin-1 because of half
        // a character at its end.
        let whole = page.lastIndex(of: UInt8(ascii: ">")).map { page[...$0] } ?? Data()
        let html = String(data: whole, encoding: .utf8) ?? String(data: whole, encoding: .isoLatin1) ?? ""
        let host = displayHost(for: baseURL)
        let title = extractMetaContent(in: html, propertyOrName: "og:title")
            ?? extractMetaContent(in: html, propertyOrName: "twitter:title")
            ?? extractTitleTag(in: html)
        let cleanedTitle = title
            .map(decodeEntities)
            .map { $0.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ") }
            .flatMap { $0.isEmpty ? nil : $0 }

        let declaredFavicon = extractFaviconHref(in: html)
            .flatMap { URL(string: $0, relativeTo: baseURL)?.absoluteURL }
            .flatMap(WebPage.address)

        return LinkMetadata(
            host: host,
            title: cleanedTitle,
            faviconURL: declaredFavicon ?? defaultFaviconURL(for: baseURL)
        )
    }

    // MARK: - Lightweight HTML extraction

    private static func extractTitleTag(in html: String) -> String? {
        guard let openRange = html.range(of: "<title\\b[^>]*>", options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let afterOpen = html[openRange.upperBound...]
        guard let closeRange = afterOpen.range(of: "</title>", options: .caseInsensitive) else {
            return nil
        }
        let raw = String(afterOpen[..<closeRange.lowerBound])
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private static func extractMetaContent(in html: String, propertyOrName key: String) -> String? {
        let pattern = "<meta\\b[^>]*>"
        var searchStart = html.startIndex
        while let range = html.range(of: pattern, options: [.regularExpression, .caseInsensitive], range: searchStart..<html.endIndex) {
            let tag = String(html[range])
            searchStart = range.upperBound
            let prop = attributeValue("property", in: tag)?.lowercased()
            let name = attributeValue("name", in: tag)?.lowercased()
            if prop == key || name == key, let content = attributeValue("content", in: tag)?.nilIfEmpty {
                return content
            }
        }
        return nil
    }

    private static func extractFaviconHref(in html: String) -> String? {
        let pattern = "<link\\b[^>]*>"
        var searchStart = html.startIndex
        var fallbackAppleIcon: String?
        while let range = html.range(of: pattern, options: [.regularExpression, .caseInsensitive], range: searchStart..<html.endIndex) {
            let tag = String(html[range])
            searchStart = range.upperBound
            guard let rel = attributeValue("rel", in: tag)?.lowercased(),
                  let href = attributeValue("href", in: tag)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !href.isEmpty,
                  !href.lowercased().hasPrefix("data:"),
                  // `ImageDecoding.icon` draws no SVG: the site's next one, or /favicon.ico.
                  URL(string: href)?.pathExtension.lowercased() != "svg"
            else { continue }
            let tokens = rel.split(whereSeparator: \.isWhitespace).map(String.init)
            if tokens.contains("icon") {
                return decodeEntities(href)
            }
            if fallbackAppleIcon == nil, tokens.contains("apple-touch-icon") || tokens.contains("apple-touch-icon-precomposed") {
                fallbackAppleIcon = decodeEntities(href)
            }
        }
        return fallbackAppleIcon
    }

    private static func attributeValue(_ name: String, in tag: String) -> String? {
        // Matches name="...", name='...', or name=unquoted
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        for group in 1...3 {
            let r = match.range(at: group)
            if r.location != NSNotFound, let swiftRange = Range(r, in: tag) {
                return String(tag[swiftRange])
            }
        }
        return nil
    }

    /// Decodes common named and numeric HTML entities.
    public static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        let named: [(String, String)] = [
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&nbsp;", " "),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&middot;", "·"),
            ("&bull;", "•"),
            ("&hellip;", "…"),
            ("&rsquo;", "’"),
            ("&lsquo;", "‘"),
            ("&rdquo;", "”"),
            ("&ldquo;", "“"),
        ]
        // Decode numeric entities first (decimal &#123; and hex &#x1F;)
        if let regex = try? NSRegularExpression(pattern: "&#(?:x([0-9a-fA-F]+)|([0-9]+));") {
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var result = ""
                var cursor = 0
                for match in matches {
                    result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    var decoded: String?
                    if match.range(at: 1).location != NSNotFound,
                       let code = UInt32(ns.substring(with: match.range(at: 1)), radix: 16),
                       let scalar = UnicodeScalar(code) {
                        decoded = String(scalar)
                    } else if match.range(at: 2).location != NSNotFound,
                              let code = UInt32(ns.substring(with: match.range(at: 2)), radix: 10),
                              let scalar = UnicodeScalar(code) {
                        decoded = String(scalar)
                    }
                    result += decoded ?? ns.substring(with: match.range)
                    cursor = match.range.location + match.range.length
                }
                result += ns.substring(from: cursor)
                out = result
            }
        }
        for (entity, replacement) in named {
            out = out.replacingOccurrences(of: entity, with: replacement)
        }
        return out
    }
}
