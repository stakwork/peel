import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PeelCore
@testable import PeelTestSupport

/// A link's title and icon are read with no tap, from an address someone
/// else may have chosen: never from this machine or its network, and never a
/// picture that costs more than an icon to decode.
struct LinkPreviewTests {
    @Test func nothingOnThisMachineIsAsked() async throws {
        let stub = try await HTTPStub(contentType: "text/html") { _, _ in "<title>Here</title>" }
        defer { stub.stop() }
        for host in ["127.0.0.1", "localhost"] {
            let preview = await LinkPreview.load(try #require(URL(string: "http://\(host):\(stub.port)/")))
            #expect(preview.title == nil && preview.icon == nil)
        }
        // Nor for the icon a public page names.
        let url = try #require(URL(string: "https://example.com/a"))
        let named = "<link rel=\"icon\" href=\"http://127.0.0.1:\(stub.port)/icon.png\">"
        #expect(await LinkPreview.icon(of: LinkMetadata.parse(page: Data(named.utf8), baseURL: url), at: url) == nil)
        #expect(stub.requests.isEmpty)
    }

    @Test(arguments: [(0, "Here"), (65_536, nil)] as [(Int, String?)])
    func onlyTheStartOfAPageIsRead(before: Int, title: String?) async throws {
        let stub = try await HTTPStub(contentType: "text/html") { _, _ in
            String(repeating: " ", count: before) + "<title>Here</title>"
        }
        defer { stub.stop() }
        let page = try await LinkPreview.metadata(at: try #require(URL(string: "http://127.0.0.1:\(stub.port)/")))
        #expect(try #require(page).title == title)
    }

    /// A page names its icon, so a public one could name one on this network.
    @Test(arguments: [
        ("http://127.0.0.1:8080/icon.png", nil), ("https://192.168.1.1/icon.png", nil),
        ("https://cdn.example.com/icon.png", "https://cdn.example.com/icon.png"),
    ] as [(String, String?)])
    func aPageCannotNameAnIconOnThisNetwork(named: String, asked: String?) throws {
        let url = try #require(URL(string: "https://example.com/a"))
        let page = LinkMetadata.parse(page: Data("<link rel=\"icon\" href=\"\(named)\">".utf8), baseURL: url)
        #expect(page.faviconURL?.absoluteString == named)
        #expect(LinkPreview.iconAddress(of: page, at: url)?.absoluteString == asked)
    }

    /// The session itself refuses to be sent on to this network
    /// (`Web.publicOnly`), whatever the first address was.
    @Test(arguments: [
        ("http://127.0.0.1:8080/", false), ("https://192.168.1.1/", false),
        ("http://example.com/a", false), ("https://www.example.com/a", true),
    ])
    func aPageCannotSendPeelOntoThisNetwork(target: String, followed: Bool) async throws {
        let page = try #require(URL(string: "https://example.com/a")), session = LinkPreview.session
        let policy = try #require(session.delegate as? any URLSessionTaskDelegate)
        let moved = try #require(HTTPURLResponse(url: page, statusCode: 302, httpVersion: nil, headerFields: nil))
        let request = URLRequest(url: try #require(URL(string: target)))
        let task = session.dataTask(with: page)
        defer { task.cancel() }
        let next: URLRequest? = await withCheckedContinuation { answer in
            let asked: Void? = policy.urlSession?(session, task: task, willPerformHTTPRedirection: moved, newRequest: request) {
                answer.resume(returning: $0)
            }
            // With no say in it, the session follows any redirect.
            if asked == nil { answer.resume(returning: request) }
        }
        #expect(next == (followed ? request : nil))
    }

    /// `sides` gray squares in one file of `type`: a few hundred bytes to a
    /// few hundred thousand, whatever they decode to.
    private func picture(_ sides: Int..., as type: UTType) throws -> Data {
        let data = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, sides.count, nil))
        for side in sides {
            let context = try #require(CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            CGImageDestinationAddImage(file, try #require(context.makeImage()), nil)
        }
        #expect(CGImageDestinationFinalize(file))
        return data as Data
    }

    @Test func anIconIsDecodedAtTheSizeItIsDrawn() throws {
        #expect(ImageDecoding.icon(try picture(512, as: .png), maxPixels: 42)?.width == 42)
        // Of the sizes in an .ico, the sharp one, not the first.
        #expect(ImageDecoding.icon(try picture(16, 48, 256, as: .ico), maxPixels: 42)?.width == 42)
        #expect(ImageDecoding.icon(try picture(16, 32, as: .ico), maxPixels: 42)?.width == 32)
    }

    @Test func aPictureNoIconNeedsIsNotDecoded() throws {
        // Small to fetch, large to decode.
        let large = try picture(3_000, as: .png)
        #expect(large.count < 131_072)
        #expect(ImageDecoding.icon(large, maxPixels: 42) == nil)
        // A picture, in a format no site has its icon in.
        #expect(ImageDecoding.icon(try picture(32, as: .tiff), maxPixels: 42) == nil)
        #expect(ImageDecoding.icon(Data("<html></html>".utf8), maxPixels: 42) == nil)
    }
}
