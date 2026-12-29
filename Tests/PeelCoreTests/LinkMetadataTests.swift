import Foundation
import Testing
@testable import PeelCore

struct LinkMetadataTests {
    @Test func parsesTitleAndFaviconFromHTML() throws {
        let base = try #require(URL(string: "https://github.com/stakwork/peel/pull/418"))
        let html = """
        <!doctype html>
        <html>
        <head>
          <meta property="og:title" content="stakwork/peel &mdash; WebPane link handling">
          <title>Fallback Title</title>
          <link rel="icon" type="image/svg+xml" href="/fluidicon.png">
        </head>
        <body></body>
        </html>
        """
        let meta = LinkMetadata.parse(page: Data(html.utf8), baseURL: base)
        #expect(meta.host == "github.com")
        #expect(meta.title == "stakwork/peel — WebPane link handling")
        #expect(meta.faviconURL?.absoluteString == "https://github.com/fluidicon.png")
    }

    @Test func fallsBackToTitleTagAndDefaultFavicon() throws {
        let base = try #require(URL(string: "https://docs.swift.org/swift-book/concurrency"))
        let html = """
        <html><head><title>  Concurrency &amp; Actors  </title></head></html>
        """
        let meta = LinkMetadata.parse(page: Data(html.utf8), baseURL: base)
        #expect(meta.host == "docs.swift.org")
        #expect(meta.title == "Concurrency & Actors")
        #expect(meta.faviconURL?.absoluteString == "https://docs.swift.org/favicon.ico")
    }

    @Test func ignoresDataURIFaviconAndResolvesAppleTouchIcon() throws {
        let base = try #require(URL(string: "https://example.com/posts/1"))
        let html = """
        <html><head>
          <link rel="icon" href="data:image/png;base64,AAAA">
          <link rel="apple-touch-icon" href="https://cdn.example.com/apple-icon.png">
        </head></html>
        """
        let meta = LinkMetadata.parse(page: Data(html.utf8), baseURL: base)
        #expect(meta.faviconURL?.absoluteString == "https://cdn.example.com/apple-icon.png")
    }

    /// Peel draws no SVG: a site that names one first still shows the icon it
    /// has for everyone else, or the one in the usual place.
    @Test(arguments: [
        (#"<link rel="icon" href="/logo.SVG?v=2"><link rel="alternate icon" href="/logo.png">"#, "/logo.png"),
        (#"<link rel="icon" href="/logo.svg">"#, "/favicon.ico"),
    ])
    func passesOverAnSVGIcon(html: String, icon: String) throws {
        let base = try #require(URL(string: "https://example.com/posts/1"))
        #expect(LinkMetadata.parse(page: Data(html.utf8), baseURL: base).faviconURL?.path == icon)
    }

    /// Peel reads the start of a page: where that ends inside a character,
    /// what came before it still reads as it was written.
    @Test func aPageCutInsideACharacterKeepsItsTitle() throws {
        let base = try #require(URL(string: "https://example.com/"))
        let page = Data("<title>Café — 中文</title><p>é".utf8).dropLast()
        #expect(LinkMetadata.parse(page: page, baseURL: base).title == "Café — 中文")
    }

    /// A page as long as `LinkPreview` reads, made only of a tag that never
    /// ends, costs no more than any other; the bound is far above what a slow
    /// machine needs.
    @Test(arguments: ["<meta", "<link", "<title"])
    func aPageOfUnendedTagsIsReadAtOnce(tag: String) throws {
        let base = try #require(URL(string: "https://example.com/"))
        let html = String(repeating: tag, count: 65_536 / tag.count)
        let elapsed = ContinuousClock().measure { _ = LinkMetadata.parse(page: Data(html.utf8), baseURL: base) }
        #expect(elapsed < .seconds(3))
    }

    @Test func shortensLongTitleWithEllipsis() {
        let long = "How we cut edge metadata fetch latency by 64% across global PoPs in production"
        let short = LinkMetadata.shortenedTitle(long, limit: 30)
        #expect(short.count <= 30)
        #expect(short.hasSuffix("…"))
    }

    @Test func fallbackPathOmitsBareRootAndShortensDeepPaths() throws {
        let root = try #require(URL(string: "https://status.sphinx.chat/"))
        #expect(LinkMetadata.fallbackPath(for: root) == nil)

        let deep = try #require(URL(string: "https://github.com/stakwork/peel/pull/418"))
        #expect(LinkMetadata.fallbackPath(for: deep) == "/stakwork/peel/pull/418")
    }

    @Test func decodesNumericAndNamedEntities() {
        #expect(LinkMetadata.decodeEntities("Tom&#39;s &amp; Maya&#x2014;Notes") == "Tom's & Maya—Notes")
    }
}
