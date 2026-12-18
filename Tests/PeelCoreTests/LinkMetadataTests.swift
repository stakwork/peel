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
        let meta = LinkMetadata.parse(html: html, baseURL: base)
        #expect(meta.host == "github.com")
        #expect(meta.title == "stakwork/peel — WebPane link handling")
        #expect(meta.faviconURL?.absoluteString == "https://github.com/fluidicon.png")
    }

    @Test func fallsBackToTitleTagAndDefaultFavicon() throws {
        let base = try #require(URL(string: "https://docs.swift.org/swift-book/concurrency"))
        let html = """
        <html><head><title>  Concurrency &amp; Actors  </title></head></html>
        """
        let meta = LinkMetadata.parse(html: html, baseURL: base)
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
        let meta = LinkMetadata.parse(html: html, baseURL: base)
        #expect(meta.faviconURL?.absoluteString == "https://cdn.example.com/apple-icon.png")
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
