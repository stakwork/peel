import Foundation
import Observation
import PeelCore

/// Lightweight, cookie-free in-memory cache of page titles and favicons for
/// message link blocks (shared across Mac and iOS).
@MainActor @Observable
public final class LinkPreviewCache {
    public struct Entry: Equatable, Sendable {
        public var title: String?
        public var faviconData: Data?
        public var isLoading: Bool

        public init(title: String? = nil, faviconData: Data? = nil, isLoading: Bool = false) {
            self.title = title
            self.faviconData = faviconData
            self.isLoading = isLoading
        }
    }

    public static let shared = LinkPreviewCache()

    /// Cached entries keyed by normalized URL string.
    public private(set) var entries: [String: Entry] = [:]

    private var inFlight: Set<String> = []
    private var order: [String] = []
    private let maxEntries = 200
    private let maxHTMLBytes = 65_536
    private let maxFaviconBytes = 131_072
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            config.timeoutIntervalForRequest = 6
            config.timeoutIntervalForResource = 8
            self.session = URLSession(configuration: config)
        }
    }

    public func entry(for url: URL) -> Entry? {
        entries[url.absoluteString]
    }

    /// Starts fetching metadata (page title + favicon) for `url` if not already
    /// cached or in flight. Safe to call repeatedly from SwiftUI `.task`.
    public func load(_ url: URL) {
        guard let webURL = WebPage.address(url) else { return }
        let key = webURL.absoluteString
        if entries[key] != nil || inFlight.contains(key) { return }
        inFlight.insert(key)
        store(Entry(isLoading: true), for: key)

        let session = self.session
        let maxHTML = self.maxHTMLBytes
        let maxIcon = self.maxFaviconBytes
        Task.detached(priority: .utility) {
            let fetched = await Self.fetch(url: webURL, session: session, maxHTML: maxHTML, maxIcon: maxIcon)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.inFlight.remove(key)
                self.store(fetched, for: key)
            }
        }
    }

    private func store(_ entry: Entry, for key: String) {
        if entries[key] == nil {
            order.append(key)
            if order.count > maxEntries {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        entries[key] = entry
    }

    private static func fetch(url: URL, session: URLSession, maxHTML: Int, maxIcon: Int) async -> Entry {
        var title: String?
        var faviconURL = LinkMetadata.defaultFaviconURL(for: url)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.1", forHTTPHeaderField: "Accept")
        request.setValue("Peel/1.0", forHTTPHeaderField: "User-Agent")

        if let (data, response) = await readBounded(request: request, session: session, limit: maxHTML),
           let http = response as? HTTPURLResponse,
           (200..<400).contains(http.statusCode) {
            let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if contentType.isEmpty || contentType.contains("html") || contentType.contains("xhtml") {
                let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
                let finalURL = http.url.flatMap(WebPage.address) ?? url
                let parsed = LinkMetadata.parse(html: html, baseURL: finalURL)
                title = parsed.title
                faviconURL = parsed.faviconURL ?? faviconURL
            }
        }

        var faviconData: Data?
        if let iconURL = faviconURL {
            var iconReq = URLRequest(url: iconURL)
            iconReq.httpMethod = "GET"
            iconReq.setValue("image/*,*/*;q=0.5", forHTTPHeaderField: "Accept")
            if let (data, response) = await readBounded(request: iconReq, session: session, limit: maxIcon),
               let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               !data.isEmpty {
                let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if !contentType.contains("html") && !contentType.contains("text/plain") {
                    faviconData = data
                }
            }
        }

        return Entry(title: title, faviconData: faviconData, isLoading: false)
    }

    private static func readBounded(request: URLRequest, session: URLSession, limit: Int) async -> (Data, URLResponse)? {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            var buffer = Data()
            buffer.reserveCapacity(min(limit, 8192))
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= limit { break }
            }
            return (buffer, response)
        } catch {
            return nil
        }
    }
}
