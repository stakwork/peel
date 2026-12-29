import CoreGraphics
import Foundation

/// What a message's link shows of the page it goes to: its title and icon,
/// read with no tap (PeelUI's `LinkPreviewCache`, for the messages
/// `ChatRow.loadsLinkPreviews` allows). Someone else may have chosen the
/// address, so it is held to a photo's rules (`Web.photo`): a public https
/// host only, for the page, wherever it sends Peel on to and its icon, with
/// no cookies and nothing kept on disk.
public struct LinkPreview: Sendable {
    public var title: String?
    public var icon: CGImage?

    /// The start of a page, which names its title and icon; the rest is not read.
    private static let pageBytes = 65_536
    /// Room for an .ico that holds its largest size uncompressed.
    private static let iconBytes = 524_288
    /// An icon is drawn 14 points wide, on a 3x screen at most.
    private static let iconPixels = 42

    static let session = Web.session(requestTimeout: 6, resourceTimeout: 8, redirect: Web.publicOnly)

    /// The title and icon of the page at `url`, as far as it gives them.
    public static func load(_ url: URL) async -> LinkPreview {
        guard Web.isPublic(url) else { return LinkPreview() }
        let page = try? await metadata(at: url)
        // Shortened here, once: a title may be the whole of the page read, and a link is drawn often.
        return await LinkPreview(title: page?.title.map { LinkMetadata.shortenedTitle($0) }, icon: icon(of: page, at: url))
    }

    static func icon(of page: LinkMetadata?, at url: URL) async -> CGImage? {
        guard let address = iconAddress(of: page, at: url),
              let data = try? await Web.get(address, limit: iconBytes, what: "the icon", session: session) else { return nil }
        return ImageDecoding.icon(data, maxPixels: iconPixels)
    }

    /// Where the icon of `page`, read at `url`, is: the page chose it, so it
    /// is held to the same rule. One that could not be read may still have an
    /// icon in the usual place.
    static func iconAddress(of page: LinkMetadata?, at url: URL) -> URL? {
        (page?.faviconURL ?? LinkMetadata.defaultFaviconURL(for: url)).flatMap { Web.isPublic($0) ? $0 : nil }
    }

    /// What the page at `url` says of itself; nil when it is not a page.
    static func metadata(at url: URL) async throws -> LinkMetadata? {
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.1", forHTTPHeaderField: "Accept")
        request.setValue("Peel/1.0", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        // A redirect that was not followed answers for itself, not for the page.
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard type.isEmpty || type.contains("html") else { return nil }
        var start = Data()
        for try await byte in bytes {
            start.append(byte)
            if start.count == pageBytes { break }
        }
        return LinkMetadata.parse(page: start, baseURL: http.url ?? url)
    }
}
