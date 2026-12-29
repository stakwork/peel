import Foundation
import Observation
import PeelCore

/// What the links in messages show of their pages (`LinkPreview`), kept in
/// memory only. Both apps' link blocks draw what is here, and ask for a page
/// only in a message whose links may load (`ChatRow.loadsLinkPreviews`).
@MainActor @Observable
public final class LinkPreviewCache {
    public static let shared = LinkPreviewCache()

    /// By the link's address.
    private var previews: [String: LinkPreview] = [:]
    /// The addresses asked for, oldest first: each is asked for once.
    @ObservationIgnored private var asked: [String] = []
    private static let limit = 200

    private init() {}

    public func preview(of url: URL) -> LinkPreview? {
        previews[url.absoluteString]
    }

    /// Reads the page at `url`, once. Safe to call again from a row's `.task`.
    public func load(_ url: URL) {
        let key = url.absoluteString
        guard !asked.contains(key) else { return }
        asked.append(key)
        if asked.count > Self.limit { previews[asked.removeFirst()] = nil }
        // Off the main thread: it parses a page and decodes a picture someone else chose.
        Task.detached(priority: .utility) {
            let preview = await LinkPreview.load(url)
            await self.keep(preview, for: key)
        }
    }

    private func keep(_ preview: LinkPreview, for key: String) {
        guard asked.contains(key) else { return }
        previews[key] = preview
    }
}
