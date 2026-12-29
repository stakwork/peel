import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// Whose links show their pages' titles unasked (`ChatRow.loadsLinkPreviews`).
/// Reading a page tells its site this device's address and that the message
/// was read, so it is asked for only in your own words and those of a contact
/// you talk with.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct LinkPreviewRowTests {
    let profile = TempProfile()

    /// The messages on screen whose links load.
    private func loading(_ rows: [ChatRow]) -> [String] {
        rows.filter(\.loadsLinkPreviews).compactMap(\.message.content)
    }

    private func open(_ chat: String, _ model: AppModel) async throws {
        model.destination = .chat(chat)
        for _ in 0..<300 where model.chatRows.first?.message.chat != chat || model.conversations.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.chatRows.first?.message.chat == chat)
    }

    @Test func onlyYourLinksAndAContactsLoad() async throws {
        let storage = try registeredStorage(profile), engine = try testEngine(storage)
        let (tribe, friend, stranger, agent) = (key2G, key3G, strangerKey, try await engine.agentPubkey())
        // Not known to be a direct message, or a tribe either.
        let unknown = keyG
        try storage.save([Tribe(pubkey: tribe, host: "tribes.test")])
        var said: [Message] = []
        func say(_ text: String, in chat: String, mine: Bool = false, thread: String? = nil, metadata: String? = nil) throws {
            let n = said.count + 1
            var fields = ["content": text]
            fields["metadata"] = metadata
            said.append(.fixture(uuid: uuid(n), serverIndex: Int64(n), chat: chat, fromMe: mine,
                                 sender: mine ? nil : sender(alias: "x"), body: try Engine.json(fields), content: text,
                                 timestamp: Int64(n) * 600_000, threadUUID: thread))
        }
        try say("mine https://a.example", in: tribe, mine: true)
        try say("a member's https://a.example", in: tribe)
        try say("mine https://b.example", in: friend, mine: true)
        let asked = try #require(said.last?.uuid)
        try say("theirs https://b.example", in: friend, thread: asked)
        try say("a list" + String(repeating: " HTTPS://b.example", count: 11), in: friend, mine: true)
        // What their agent, or yours, sent for them: a send it asked for, and an
        // automation's post from a Peel that did not mark those yet.
        for mine in [false, true] {
            try say("https://c.example", in: friend, mine: mine, metadata: MessageMetadata.noPreviews)
            try say("[Agent] https://c.example", in: friend, mine: mine)
            try say("[Agent] \u{301}https://c.example", in: friend, mine: mine)
        }
        // Someone who added you, and you have not answered, though an automation of yours posted there.
        try say("a stranger's https://d.example", in: stranger)
        try say("[Agent] hello", in: stranger, mine: true)
        try say("mine https://g.example", in: unknown, mine: true)
        try say("https://g.example", in: unknown)
        try say("mine https://e.example", in: agent, mine: true)
        try say("the agent's reply https://e.example", in: agent)
        var commit = Storage.Commit()
        commit.contacts = [(friend, true), (stranger, true), (agent, true)]
        commit.messages = said.map { ($0, trustSender: false, replaces: nil) }
        _ = try storage.apply(commit)

        let model = AppModel(platform: .stub(), profile: Profile(developmentAt: profile.url))
        model.phase = .ready
        await model.attach(engine)
        for (chat, links) in [
            (tribe, ["mine https://a.example"]), (stranger, []), (agent, ["mine https://e.example"]),
            (unknown, ["mine https://g.example"]), (friend, ["mine https://b.example", "theirs https://b.example"]),
        ] {
            try await open(chat, model)
            #expect(loading(model.chatRows) == links)
        }
        // In its thread, where what you wrote is the original.
        model.openThread(ThreadRef(chat: friend, uuid: asked))
        for _ in 0..<300 where model.threadRows.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(loading(model.threadRows).last == "theirs https://b.example")
        // Auto download media turned off, with that chat on screen.
        model.autoDownloadsMedia = false
        #expect(loading(model.chatRows) == ["mine https://b.example"])
        await engine.close()
    }

    /// A tribe whose link previews you turned on: every member's links load,
    /// still never what an agent wrote nor a message of more than ten links.
    /// Off again, or with Auto download media off, none do. The choice is the
    /// account's (`peel.link_previews`), and is a tribe's alone.
    @Test func aTribeYouTrustShowsItsMembersLinks() async throws {
        let storage = try registeredStorage(profile)
        let (tribe, friend) = (key2G, key3G)
        // Before the engine starts: it knows the tribes stored then.
        try storage.save([Tribe(pubkey: tribe, host: "tribes.test")])
        let engine = try testEngine(storage)
        var said: [Message] = []
        func say(_ text: String, metadata: String? = nil) throws {
            let n = said.count + 1
            var fields = ["content": text]
            fields["metadata"] = metadata
            said.append(.fixture(uuid: uuid(n), serverIndex: Int64(n), chat: tribe, fromMe: false, sender: sender(alias: "x"),
                                 body: try Engine.json(fields), content: text, timestamp: Int64(n) * 600_000))
        }
        try say("a member's https://a.example")
        try say("https://c.example", metadata: MessageMetadata.noPreviews)
        try say("[Agent] https://c.example")
        try say("a list" + String(repeating: " https://b.example", count: 11))
        var commit = Storage.Commit()
        commit.contacts = [(friend, true)]
        commit.messages = said.map { ($0, trustSender: false, replaces: nil) }
        _ = try storage.apply(commit)

        let model = AppModel(platform: .stub(), profile: Profile(developmentAt: profile.url))
        model.phase = .ready
        await model.attach(engine)
        try await open(tribe, model)
        #expect(loading(model.chatRows).isEmpty && !model.showsLinkPreviews(in: tribe))

        try await model.setLinkPreviews(true, in: tribe)
        #expect(loading(model.chatRows) == ["a member's https://a.example"])
        #expect(try await engine.tribesShowingLinks() == [tribe])
        model.autoDownloadsMedia = false
        #expect(loading(model.chatRows).isEmpty)
        model.autoDownloadsMedia = true

        try await model.setLinkPreviews(false, in: tribe)
        #expect(loading(model.chatRows).isEmpty)
        #expect(try await engine.tribesShowingLinks().isEmpty)
        // A direct message has its own rule.
        await #expect(throws: Engine.Failure.self) { try await model.setLinkPreviews(true, in: friend) }
        await engine.close()
    }
}
