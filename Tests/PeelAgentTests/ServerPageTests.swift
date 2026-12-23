import AgentKit
import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore

/// Jamie's page about a person's own server, put in strut by Peel.
@MainActor
struct ServerPageTests {
    /// The buttons it names are the ones on the screen, and it names no kind of server.
    @Test func itNamesTheScreensButtons() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "Apps/Mac/Peel/Localizable.xcstrings"))) as? [String: Any]
        let shown = try #require(catalog?["strings"] as? [String: Any])
        for name in ["Private server", "Set up a server", "Connect private server", "Continue", "Copy line", "Approve", "Open", "Show the line",
                     "Renew", "Copy key", "Add a person", "Copy their code", "Remove", "Update app…", "Cancel"] {
            #expect(shown[name] != nil, "\(name) is no button")
            let words = ServerPage.page.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            #expect(words.contains("**\(name)**") || words.contains("[\(name)]") || words.contains("**\(name).**"), "\(name)")
        }
        #expect(!ServerPage.page.lowercased().contains("lightning") && !ServerPage.prompt.lowercased().contains("lightning"))
        #expect(MessageMarkup.serverScreenLinks(in: ServerPage.page).count == 1)
    }

    /// In the strut Peel ships: put there once, replaced by the next Peel's,
    /// and left alone once the person changed it.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: BundledStrut.staged.appending(path: "build/steps/lib/automation/create.js").path)),
          .timeLimit(.minutes(3)))
    func aChangedPageIsLeftAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "peel-page-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let strut = try #require(BundledStrut(folder: BundledStrut.staged, data: root.appending(path: "data"),
                                              secretKey: FileItem(file: root.appending(path: "strut-key"))))
        defer { strut.stop(quietly: true) }
        let server = try await strut.start()
        let client = AutomationsClient(server: server)

        func older(_ text: String) -> Data {
            PackageZip.make(["strut.yaml": Data("package: \(ServerPage.package)\nversion: 0.9.0\ndescription: Old.\n".utf8),
                             "concepts/\(ServerPage.title).md": Data(ServerPage.page.replacing("A person can connect", with: text).utf8)])
        }
        func page() async throws -> (id: String, docs: String) {
            let found = try await server.run(step: "graph/find", ["node_type": "Concept", "limit": 500])
            let all = found["nodes"]?.array ?? found["results"]?.array ?? []
            let mine = all.filter { ($0["name"] ?? $0["properties"]?["name"])?.string?.contains(ServerPage.title) == true }
            #expect(mine.count == 1, "\(String("\(found)".prefix(600)))")
            let id = try #require(mine.first?["ref_id"]?.string)
            let whole = try await server.run(step: "graph/graph-get", ["ref_id": .string(id)])
            return (id, "\(whole)")
        }

        try await client.install(page: older("Old words: a person can connect"))
        #expect(try await page().docs.contains("Old words"))
        try await client.installServerPage()
        #expect(try await !page().docs.contains("Old words"))
        try await client.installServerPage()

        let id = try await page().id
        _ = try await server.run(step: "graph/edit-node", ["ref_id": .string(id), "edits": [["old": "A person can connect", "new": "My words: a person can connect"]]])
        #expect(try await page().docs.contains("My words"))
        try await client.install(page: older("Newer words: a person can connect"))
        let docs = try await page().docs
        #expect(docs.contains("My words") && !docs.contains("Newer words"))
    }
}
