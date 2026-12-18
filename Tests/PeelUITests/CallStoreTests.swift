import Foundation
import os
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// A call server on this machine that never answers: each watch's feed says
/// `.unknown` once and nothing more, so a test says who is on.
private let server = "127.0.0.1:9"

/// What the sidebar and the cards know of calls, on a real engine and profile.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct CallStoreTests {
    let profile = TempProfile()

    private func link(_ n: Int) throws -> CallLink {
        try #require(CallLink(link: "http://\(server)/rooms/sphinx.call.\(n)", server: server))
    }

    private func attached() throws -> (CallStore, Engine, Storage) {
        let storage = try profile.storage()
        try storage.set(server, for: .callServer)
        let engine = try testEngine(storage)
        let calls = CallStore(provider: NoCalls())
        calls.attach(engine, server: server)
        return (calls, engine, storage)
    }

    /// Starts a watch and waits for its feed's first word, so nothing the
    /// feed says later overwrites the presence a test sets.
    private func watch(_ link: CallLink, in chat: String, on calls: CallStore) async throws -> Task<Void, Never> {
        calls.presence[link.room] = .ended
        let task = Task { await calls.watch(link, in: chat) }
        try await until { calls.presence[link.room] == .unknown }
        return task
    }

    @Test func eachChatShowsItsBusiestWatchedCall() async throws {
        let (calls, engine, _) = try attached()
        let small = try link(1), big = try link(2)
        let quiet = try await watch(small, in: "02aa", on: calls)
        let bigHere = try await watch(big, in: "02aa", on: calls)
        // The same call posted in another chat lights that chat too.
        let bigThere = try await watch(big, in: "02bb", on: calls)

        calls.presence[small.room] = .live(people(2))
        calls.presence[big.room] = .live(people(3))
        #expect(calls.liveCounts == ["02aa": 3, "02bb": 3])
        #expect(calls.liveCount(in: "02aa") == 3)

        calls.presence[big.room] = .ended
        #expect(calls.liveCounts == ["02aa": 2])
        #expect(calls.liveCount(in: "02bb") == 0)

        // A watch stopped (its card scrolled away) takes its count with it.
        quiet.cancel()
        try await until { calls.presence[small.room] == nil }
        #expect(calls.liveCounts.isEmpty)
        bigHere.cancel()
        bigThere.cancel()
        await engine.close()
    }

    @Test func theCallYouAreOnCountsInItsChatUntilItDrops() throws {
        let (calls, _, _) = try attached()
        let room = try link(1)
        let call = OnCall(link: room, chat: "02aa", people: people(4))
        calls.call = call
        #expect(calls.isOnCall(room.room))
        #expect(!calls.isOnCall(try link(2).room))
        // No watch of its own, and more than any watched call there.
        #expect(calls.liveCount(in: "02aa") == 4)
        #expect(calls.liveCount(in: "02bb") == 0)
        #expect(calls.otherCall(than: try link(2).room) == "#tribe")
        #expect(calls.otherCall(than: room.room) == nil)

        call.isOn = false
        #expect(!calls.isOnCall(room.room))
        #expect(calls.liveCount(in: "02aa") == 0)
        #expect(calls.otherCall(than: nil) == nil)
    }

    /// An encrypted call posted again without its key is another call: on
    /// the room in the clear, opening the link with the key joins that, never
    /// the call already on (docs/jamie-calls.md, "From a box").
    @Test func theSameRoomWithItsKeyIsAnotherCall() async throws {
        let (calls, engine, _) = try attached()
        let keyed = try #require(CallLink(link: "http://\(server)/rooms/sphinx.call.1#\(CallLink.newKey())", server: server))
        let clear = OnCall(link: try link(1), chat: "02aa", people: people(2))
        calls.call = clear
        #expect(await calls.join(try link(1), in: "02aa"))
        // Asked of the call server (which never answers here), not taken for the call already on.
        #expect(await calls.join(keyed, in: "02aa") == false)
        #expect(calls.failures[keyed.room] != nil)
        await engine.close()
    }

    @Test func aNewerDeviceTakesTheCallYouAreOnButNotAnEarlierOne() throws {
        let (calls, _, _) = try attached()
        var notices: [String: String?] = [:]
        calls.chatNotice = { chat, change in notices[chat] = change(nil) }
        let earlier = OnCall(link: try link(1), chat: "02aa", people: people(2))
        let now = OnCall(link: try link(2), chat: "02bb", people: people(2))
        calls.call = now

        // A handoff from a call already left changes nothing.
        calls.movedAway(earlier)
        #expect(calls.call === now)
        #expect(notices.isEmpty)

        calls.movedAway(now)
        #expect(calls.call == nil)
        #expect(notices["02bb"] == "The call moved to your other device.")
    }

    @Test func theHandoffNoticeGoesWhenYouLeaveItsChat() throws {
        let (calls, _, _) = try attached()
        var notices: [String: String] = [:]
        calls.chatNotice = { chat, change in notices[chat] = change(notices[chat]) }
        let now = OnCall(link: try link(1), chat: "02bb", people: people(2))
        calls.call = now
        calls.movedAway(now)
        #expect(notices["02bb"] == "The call moved to your other device.")

        calls.chatChanged(to: "02bb")
        #expect(notices["02bb"] != nil)
        calls.chatChanged(to: "02cc")
        #expect(notices["02bb"] == nil)
    }


    private func ticket(_ link: CallLink, identity: String = "me-phone", name: String = "Tom") -> CallTicket {
        CallTicket(
            serverURL: URL(string: "ws://127.0.0.1:9")!, token: "token", room: link.room, identity: identity,
            participantName: name, expires: .now.addingTimeInterval(600), roomAdmin: false
        )
    }

    private func device(_ identity: String, _ name: String) -> CallParticipant {
        CallParticipant(identity: identity, nickname: name, avatarURL: nil)
    }

    /// A store with a provider that records joins, and the call on the room
    /// being joined (`here`) as the presence snapshot has it.
    private func joining(_ here: [CallParticipant]) throws -> (CallStore, Engine, Joins) {
        let storage = try profile.storage()
        try storage.set(server, for: .callServer)
        let engine = try testEngine(storage)
        let joins = Joins()
        let calls = CallStore(provider: joins)
        calls.attach(engine, server: server)
        calls.peopleOnCall = { _ in here }
        return (calls, engine, joins)
    }

    @Test func joiningWhereYourOtherDeviceIsAsksBeforeConnectingAndNothingMovesUntilYouChoose() async throws {
        for choice in ["switch", "stay", "cancel"] {
            let (calls, engine, joins) = try joining([device("tom-tablet", "Tom"), device("eve", "Eve")])
            let room = try link(1)
            let earlier = OnCall(link: try link(2), chat: "02bb", people: people(2))
            calls.call = earlier
            let attempt = Task { try await calls.join(with: ticket(room), link: room, chat: "02aa", camera: false, engine: engine) }
            defer { attempt.cancel() }

            // Asked first: nothing is connected, and the call you are on is untouched.
            try await until { calls.choosingDevice != nil }
            try #require(calls.choosingDevice?.link == room)
            #expect(joins.joined.isEmpty)
            #expect(calls.call === earlier)
            #expect(!earlier.left)

            switch choice {
            case "switch": calls.switchToThisDevice()
            case "stay": calls.stayOnBothDevices()
            default: calls.cancelDeviceChoice()
            }
            let joined = try await attempt.value
            await calls.leaving?.value
            #expect(calls.choosingDevice == nil)
            switch choice {
            case "switch":
                #expect(joined)
                #expect(joins.joined.map { $0.stay } == [false])
                #expect(earlier.left)
            case "stay":
                #expect(joined)
                #expect(joins.joined.map { $0.stay } == [true])
                #expect(earlier.left)
            default:
                // Cancelled: never connected, and neither call touched.
                #expect(!joined)
                #expect(joins.joined.isEmpty)
                #expect(calls.call === earlier)
                #expect(!earlier.left)
            }
            await engine.close()
        }
    }

    @Test func joiningWithNoOtherDeviceOfYoursOnTheCallJustJoins() async throws {
        let room = try link(1)
        // Another name, Jamie, and this side's own identity are not another device.
        let (calls, engine, joins) = try joining([device("eve", "Eve"), device("jamie-1", "Jamie"), device("me-phone", "Tom")])
        let joined = try await calls.join(with: ticket(room, name: "Tom"), link: room, chat: "02aa", camera: false, engine: engine)
        #expect(joined)
        #expect(calls.choosingDevice == nil)
        #expect(joins.joined.map { $0.stay } == [false])
        await engine.close()
    }

    @Test func lockingStopsTheRecentCallsWatchesAndUnlockingStartsThemAgain() async throws {
        let (calls, engine, storage) = try attached()
        let room = try link(1).room
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02dm", ready: true)],
            messages: [(.fixture(
                uuid: "call", type: MessageType.call, chat: "02dm", content: "http://\(server)/rooms/\(room)",
                timestamp: Date.now.addingTimeInterval(-60).millisecondsSince1970
            ), false, nil)]
        ))
        calls.watchesRecent = true
        let observing = Task { try? await calls.observeRecent(storage) }
        try await until { calls.presence[room] == .unknown }

        calls.watchesRecent = false
        try await until { calls.presence[room] == nil }

        calls.watchesRecent = true
        try await until { calls.presence[room] == .unknown }
        observing.cancel()
        await engine.close()
    }

    /// While a Talk call is on, no group call is joined or started: two
    /// rooms would both hear the microphone (docs/talk.md). A join that got
    /// past the check would fail on the call server instead, in other words.
    @Test func aTalkCallKeepsGroupCallsWaiting() async throws {
        let (calls, engine, _) = try attached()
        let call = try link(1)
        calls.busy = { "Hang up the call with Jamie first." }
        #expect(await calls.join(call, in: "02dm") == false)
        #expect(calls.failures[call.room] == "Hang up the call with Jamie first.")
        #expect(await calls.start(in: "02dm", audioOnly: true) == false)
        await engine.close()
    }
}

extension CallStoreTests {
    /// A call with a box's Jamie (docs/jamie-calls.md, "From a box"): a new
    /// room with a key, the box asked in with them before anything is
    /// posted, recording on the canvas only where the chat says so. A box
    /// that would not come posts nothing and says why in the chat; one that
    /// came has the link posted with its key after `#`.
    @Test func aBoxsJamieIsAskedInBeforeTheCallIsPosted() async throws {
        let storage = try registeredStorage(profile, contact: key2G)
        try storage.set(server, for: .callServer)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let engine = try testEngine(storage)
        await engine.useTransportForTesting(Transport(publishing: { _, _ in writes.withLock { $0 += 1 } }))
        let calls = CallStore(provider: NoCalls())
        calls.attach(engine, server: server)
        var notices: [String: String] = [:]
        calls.chatNotice = { chat, change in notices[chat] = change(notices[chat]) }
        var asked: [(link: CallLink, record: Bool, writes: Int)] = []
        calls.boxCall = { _, link, record in
            asked.append((link, record, writes.withLock { $0 }))
            throw PeelError("Jamie from lab.example.com can't join a call right now: it isn't ready.")
        }
        let jamie = CallJamie.box(BoxFixture.box("https://lab.example.com"))
        let posted = { try rows(self.profile, "SELECT content FROM message WHERE type = \(MessageType.call)").map { $0["content"] as String } }

        let refused = await calls.start(in: key2G, audioOnly: true, jamie: jamie)
        let said = notices[key2G]
        calls.setRecordsOnCanvas(true, in: key2G)
        calls.boxCall = { _, link, record in asked.append((link, record, writes.withLock { $0 })) }
        let postedBefore = try posted(), writesBefore = writes.withLock { $0 }
        // The call server never answers: the join fails, after the call was posted.
        _ = await calls.start(in: key2G, audioOnly: true, jamie: jamie)
        // Shut down whatever the expectations say: mqtt-nio requires it before its client is freed.
        await engine.disconnect()

        #expect(!refused && postedBefore.isEmpty && writesBefore == 0)
        #expect(asked.count == 2 && asked[0].link.encryptionKey != nil && !asked[0].record)
        #expect(said == "Could not start the call. Jamie from lab.example.com can't join a call right now: it isn't ready.")
        let call = try #require(asked.last)
        #expect(call.record && call.writes == 0)
        let content = try #require(try posted().first)
        #expect(content.contains(call.link.url.absoluteString) && call.link.url.fragment != nil)
        #expect(CallLink(message: content, server: server) == call.link)
    }

    /// The start-call options are stored per chat: starting a call keeps its
    /// Jamie (No Jamie included) with Record on the canvas and Include Peel
    /// windows for that chat alone, without affecting other chats, and the
    /// account opening again brings them back.
    @Test func startingACallPersistsAndRestoresCallStartSettings() async throws {
        let storage = try registeredStorage(profile, contact: key2G)
        try storage.set(server, for: .callServer)
        let engine = try testEngine(storage)
        await engine.useTransportForTesting(Transport(publishing: { _, _ in }))
        let calls = CallStore(provider: NoCalls())
        calls.attach(engine, server: server)
        calls.boxCall = { _, _, _ in }
        let jamie = CallJamie.box(BoxFixture.box("https://lab.example.com"))
        let otherChat = "other-tribe"

        calls.setIncludePeelWindows(true, in: key2G)
        calls.setRecordsOnCanvas(true, in: key2G)
        _ = await calls.start(in: key2G, audioOnly: true, jamie: jamie)

        let expected = CallStartSettings(
            jamie: jamie.source.id,
            includePeelWindows: true,
            recordOnCanvas: true
        )
        let saved = try await engine.callStartSettings()
        #expect(saved == [key2G: expected])
        #expect(calls.startSettings(in: otherChat) == CallStartSettings())
        #expect(!calls.includePeelWindows(in: otherChat))
        #expect(!calls.recordsOnCanvas(in: otherChat))

        let restored = CallStore(provider: NoCalls())
        let settings = await engine.settings()
        restored.attach(engine, server: server, startSettings: settings.callStartSettings ?? [:])
        #expect(restored.startSettings == saved)
        #expect(restored.includePeelWindows(in: key2G))
        #expect(restored.recordsOnCanvas(in: key2G))
        #expect(!restored.includePeelWindows(in: otherChat))
        #expect(!restored.recordsOnCanvas(in: otherChat))

        // A call with No Jamie keeps No Jamie for the next one in that chat,
        // and leaves Record on the canvas as it was set there.
        restored.setIncludePeelWindows(false, in: key2G)
        _ = await restored.start(in: key2G, audioOnly: true, jamie: nil)
        let afterPlain = try await engine.callStartSettings()
        await engine.disconnect()

        #expect(afterPlain == [
            key2G: CallStartSettings(
                jamie: "",
                includePeelWindows: false,
                recordOnCanvas: true
            ),
        ])
    }

    /// A tribe left or deleted drops the options kept for it, with the
    /// account too, and every other chat keeps its own.
    @Test func forgettingAChatDropsOnlyItsStartSettings() async throws {
        let engine = try testEngine(try registeredStorage(profile, contact: key2G))
        let calls = CallStore(provider: NoCalls())
        calls.attach(engine, server: server)
        let tribe = "left-tribe"
        calls.setRecordsOnCanvas(true, in: tribe)
        calls.setIncludePeelWindows(true, in: key2G)

        calls.forgetStartSettings(in: tribe)

        let left = [key2G: CallStartSettings(includePeelWindows: true)]
        #expect(calls.startSettings == left)
        // The writes go in order: the account ends with the last one.
        var kept: [String: CallStartSettings] = [:]
        for _ in 0..<200 {
            kept = try await engine.callStartSettings()
            if kept == left { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(kept == left)
    }
}

private func people(_ count: Int) -> [CallParticipant] {
    (1...count).map { CallParticipant(identity: "person-\($0)", nickname: "Person \($0)", avatarURL: nil) }
}

/// Waits for `condition`, up to two seconds.
@MainActor
private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out")
}

/// Joins nothing: these tests never join.
private struct NoCalls: CallProvider {
    func join(_ ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool, includePeelWindows: Bool) throws -> any OngoingCall {
        throw PeelError("no calls here")
    }
}

/// A call this device is on, as the platform would report it.
@MainActor
private final class OnCall: OngoingCall {
    let link: CallLink
    let chat: String
    let title = "#tribe"
    let identity = "me"
    var isOn = true
    var isRecording = false
    let wantsCamera = false
    let people: [CallParticipant]
    var movedAway: (() -> Void)?
    var left = false

    init(link: CallLink, chat: String, people: [CallParticipant]) {
        self.link = link
        self.chat = chat
        self.people = people
    }

    func leave() async { left = true }
}

/// Records the calls it joins, and how.
@MainActor
private final class Joins: CallProvider {
    var joined: [(link: CallLink, stay: Bool)] = []

    func join(_ ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool, includePeelWindows: Bool) throws -> any OngoingCall {
        joined.append((link, stay))
        return OnCall(link: link, chat: chat, people: [])
    }
}
