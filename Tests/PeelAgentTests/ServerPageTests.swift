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
                     "Renew", "Copy public key", "Add a person", "Copy their code", "Remove", "Add", "Add app…", "Update app…", "Cancel", "New code", "Use here"] {
            #expect(shown[name] != nil, "\(name) is no button")
            let words = ServerPage.page.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            #expect(words.contains("**\(name)**") || words.contains("[\(name)]") || words.contains("**\(name).**"), "\(name)")
        }
        #expect(!ServerPage.page.lowercased().contains("lightning") && !ServerPage.prompt.lowercased().contains("lightning"))
        #expect(MessageMarkup.serverScreenLinks(in: ServerPage.page).count == 1)
    }

    /// In the strut Peel ships: replaced by the next Peel's, and never put
    /// over a page of the person's own. (One strut says was changed, or can't
    /// tell of: `AppPackageTests`.)
    @Test(.enabled(if: FileManager.default.fileExists(atPath: BundledStrut.staged.appending(path: "build/steps/lib/automation/create.js").path)),
          .timeLimit(.minutes(3)), arguments: [false, true])
    func onlyPeelsOwnPageIsReplaced(theirs: Bool) async throws {
        // An older strut fails here in ways that say nothing (no such step).
        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let pinned = try String(contentsOf: repo.appending(path: "Vendor/strut.lock"), encoding: .utf8)
            .split(separator: "\n").first { !$0.hasPrefix("#") }.map(String.init)
        let desktop = try JSONSerialization.jsonObject(with: Data(contentsOf: BundledStrut.staged.appending(path: "desktop.json"))) as? [String: Any]
        try #require(desktop?["strut"] as? String == pinned,
                     "The strut staged at \(BundledStrut.staged.path) is not the one in Vendor/strut.lock: run scripts/stage-strut.sh, or point PEEL_STRUT_STAGE at one that is")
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
        func id() async throws -> String {
            let found = try await server.run(step: "graph/find", ["node_type": "Concept", "limit": 500])
            let all = found["nodes"]?.array ?? found["results"]?.array ?? []
            let mine = all.filter { ($0["name"] ?? $0["properties"]?["name"])?.string?.contains(ServerPage.title) == true }
            #expect(mine.count == 1, "\(String("\(found)".prefix(600)))")
            return try #require(mine.first?["ref_id"]?.string)
        }
        func page() async throws -> String { "\(try await server.run(step: "graph/graph-get", ["ref_id": .string(try await id())]))" }

        if theirs {
            // A page of the person's own by the same name, there before Peel's.
            _ = try await server.run(step: "graph/create-node", ["node_type": "Concept", "node_data": [
                "name": .string(ServerPage.title), "docs": "My words: a person can connect"]])
            // strut may refuse the whole package for it; what counts is the page.
            try? await client.installServerPage()
            try? await client.install(page: older("Newer words: a person can connect"))
            let docs = try await page()
            #expect(docs.contains("My words") && !docs.contains("Newer words"))
        } else {
            try await client.install(page: older("Old words: a person can connect"))
            #expect(try await page().contains("Old words"))
            // strut has no way to change the text of a page an app brought
            // (`graph/edit-node` skips it): a person's words go on a page
            // under it. Nothing is removed while there is one.
            let edit = try await server.run(step: "graph/edit-node", ["ref_id": .string(try await id()), "edits": [["old": "Old words", "new": "My words"]]])
            #expect("\(edit)".contains("skipped"), "\(edit)")
            _ = try await server.run(step: "graph/create-triplet", [
                "source_ref_id": .string(try await id()), "edge_type": "PARENT_OF", "target_type": "Concept",
                "target_data": ["name": "My Server Notes", "docs": "My notes"]])
            await #expect(throws: PeelError.self) { try await client.installServerPage() }
            #expect(try await page().contains("Old words"))
            let under = try await server.run(step: "graph/graph-neighbors", ["ref_id": .string(try await id()), "edge_type": ["PARENT_OF"], "direction": "forward"])
            #expect(under.array?.map { $0["name"]?.string } == ["My Server Notes"])
            // Moved, as the words say, the newer one goes in.
            _ = try await server.run(step: "graph/delete-edge", ["source_ref_id": .string(try await id()), "edge_type": "PARENT_OF",
                                                                 "target_ref_id": .string(try #require(under.array?.first?["ref_id"]?.string))])
            try await client.installServerPage()
            #expect(try await !page().contains("Old words"))
        }
    }
}
