import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The live text as LiveKit Agents publish it on `lk.transcription`
/// (agents-js 1.x): the agent's reply in chunks of one stream per segment,
/// the member's words sent whole on a new stream each time they change,
/// both from the agent's participant, told apart by the transcribed track.
struct TalkTranscriptTests {
    private let you = "m-1", agent = "a-1", yourTrack = "TR_mic", agentTrack = "TR_agent"

    private func attributes(_ segment: String, track: String, final: Bool = false) -> [String: String] {
        ["lk.segment_id": segment, "lk.transcribed_track_id": track, "lk.transcription_final": final ? "true" : "false"]
    }

    private func receive(_ transcript: inout TalkTranscript, _ chunk: String, stream: String, sender: String? = nil,
                         _ attributes: [String: String]) {
        transcript.receive(chunk, stream: stream, sender: sender ?? agent, attributes: attributes,
                           you: you, yourTracks: [yourTrack])
    }

    @Test func foldsEachSpeakersSegmentsIntoLines() {
        var transcript = TalkTranscript()
        // The member's words, whole each time, on a new stream: replaced.
        receive(&transcript, "what's on", stream: "s1", attributes("u1", track: yourTrack))
        receive(&transcript, "what's on my calendar", stream: "s2", attributes("u1", track: yourTrack, final: true))
        // The agent's reply, chunk by chunk on one stream: added up.
        receive(&transcript, "You have", stream: "s3", attributes("r1", track: agentTrack))
        receive(&transcript, " two meetings.", stream: "s3", attributes("r1", track: agentTrack))
        #expect(transcript.lines.map(\.speaker) == [.you, .agent])
        #expect(transcript.lines.map(\.text) == ["what's on my calendar", "You have two meetings."])
        #expect(transcript.lines.map(\.isFinal) == [true, false])
        receive(&transcript, "", stream: "s3", attributes("r1", track: agentTrack, final: true))
        #expect(transcript.lines.last?.isFinal == true)
        // The same segment id from each side is two lines.
        receive(&transcript, "and you?", stream: "s4", attributes("r1", track: yourTrack))
        #expect(transcript.lines.count == 3)
    }

    /// Whose words: the member's when the stream names one of their tracks,
    /// or came from their own identity; the agent's otherwise.
    @Test(arguments: [
        ("TR_mic", "a-1", TalkLine.Speaker.you),
        (nil, "m-1", .you),
        ("TR_agent", "a-1", .agent),
        (nil, "a-1", .agent),
    ] as [(String?, String, TalkLine.Speaker)])
    func tellsTheMemberFromTheAgent(track: String?, sender: String, speaker: TalkLine.Speaker) {
        var transcript = TalkTranscript()
        transcript.receive("hi", stream: "s", sender: sender, attributes: track.map { ["lk.transcribed_track_id": $0] } ?? [:],
                           you: you, yourTracks: [yourTrack])
        #expect(transcript.lines.first?.speaker == speaker)
    }

    @Test func keepsTheNewestLinesAndShowsTextCleaned() {
        var transcript = TalkTranscript()
        for n in 0..<(TalkTranscript.maxLines + 5) {
            receive(&transcript, "line\u{202E} \(n)\n", stream: "s\(n)", attributes("seg\(n)", track: agentTrack))
        }
        #expect(transcript.lines.count == TalkTranscript.maxLines)
        #expect(transcript.lines.first?.text == "line 5")
        // A segment that went is a new line if it comes again, not a lost one.
        receive(&transcript, "back", stream: "x", attributes("seg0", track: agentTrack))
        #expect(transcript.lines.last?.text == "back")
    }
}

/// Where Jamie's cards go in the live text (`TalkCardAnchor`): under the
/// reply they came with, whose line LiveKit Agents send in time with its
/// audio, so usually after the card.
struct TalkCardAnchorTests {
    private let you = "m-1", yourTrack = "TR_mic", agentTrack = "TR_agent"

    /// A line of the member's or Jamie's, done or still being said.
    private func say(_ transcript: inout TalkTranscript, _ segment: String, _ speaker: TalkLine.Speaker,
                     final: Bool = true) {
        let attributes = ["lk.segment_id": segment, "lk.transcribed_track_id": speaker == .you ? yourTrack : agentTrack,
                          "lk.transcription_final": final ? "true" : "false"]
        transcript.receive("words", stream: segment, sender: "a-1", attributes: attributes, you: you, yourTracks: [yourTrack])
    }

    @Test func aCardBeforeJamiesReplyGoesUnderIt() {
        var transcript = TalkTranscript()
        say(&transcript, "u1", .you)
        let card = TalkCardAnchor(transcript)
        #expect(card.linesAbove(in: transcript) == 1)
        say(&transcript, "r1", .agent, final: false)
        #expect(card.linesAbove(in: transcript) == 2)
        say(&transcript, "r1", .agent)
        say(&transcript, "u2", .you)
        #expect(card.linesAbove(in: transcript) == 2)
    }

    /// Jamie's line being said is the reply, even when another of Jamie's
    /// (a job's summary) follows it.
    @Test func aCardDuringJamiesReplyGoesUnderIt() {
        var transcript = TalkTranscript()
        say(&transcript, "u1", .you)
        say(&transcript, "r1", .agent, final: false)
        let card = TalkCardAnchor(transcript)
        #expect(card.linesAbove(in: transcript) == 2)
        say(&transcript, "r1", .agent)
        say(&transcript, "r2", .agent)
        #expect(card.linesAbove(in: transcript) == 2)
    }

    @Test func aCardAfterJamiesReplyStaysAboveTheMembersNextLine() {
        var transcript = TalkTranscript()
        say(&transcript, "u1", .you)
        say(&transcript, "r1", .agent)
        let card = TalkCardAnchor(transcript)
        #expect(card.linesAbove(in: transcript) == 2)
        say(&transcript, "u2", .you, final: false)
        #expect(card.linesAbove(in: transcript) == 2)
        say(&transcript, "u2", .you)
        say(&transcript, "r2", .agent)
        #expect(card.linesAbove(in: transcript) == 2)
    }

    /// A card with no line after it is at the end, in a call with no line
    /// yet too; the first line then goes above it if it is Jamie's.
    @Test(arguments: [(TalkLine.Speaker.agent, 1), (.you, 0)] as [(TalkLine.Speaker, Int)])
    func aCardWithNoLineAfterIsAtTheEnd(first: TalkLine.Speaker, linesAbove: Int) {
        var transcript = TalkTranscript()
        let card = TalkCardAnchor(transcript)
        #expect(card.linesAbove(in: transcript) == 0)
        say(&transcript, "l1", first)
        #expect(card.linesAbove(in: transcript) == linesAbove)
    }

    /// The cap on lines moves no card: each stays by its line while that is
    /// kept, then is at the top, where its lines were.
    @Test func theCapMovesNoCard() {
        var transcript = TalkTranscript()
        let opening = TalkCardAnchor(transcript)
        say(&transcript, "u0", .you)
        let first = TalkCardAnchor(transcript)
        say(&transcript, "r0", .agent)
        say(&transcript, "u1", .you)
        say(&transcript, "r1", .agent, final: false)
        let second = TalkCardAnchor(transcript)
        for n in 2...(TalkTranscript.maxLines + 3) {
            say(&transcript, "u\(n)", .you)
            let ids = transcript.lines.map(\.id)
            let underR0 = ids.firstIndex(of: "agent/r0").map { $0 + 1 } ?? 0
            let underR1 = ids.firstIndex(of: "agent/r1").map { $0 + 1 } ?? 0
            #expect(opening.linesAbove(in: transcript) == 0)
            #expect(first.linesAbove(in: transcript) == underR0)
            #expect(second.linesAbove(in: transcript) == underR1)
        }
        #expect(!transcript.lines.contains { $0.speaker == .agent })
    }
}

/// The call's encryption as the call screen says it: a track of the agent's
/// that won't decrypt (or a text packet) leaves Jamie unheard, the member's
/// own that won't encrypt leaves them unheard, and a track that recovers
/// clears its part.
struct TalkEncryptionTests {
    @Test func saysWhatFailsAndClearsWhatRecovers() {
        var encryption = TalkEncryption()
        #expect(encryption.notice == nil)
        encryption.track("TR_mic", local: true, failed: true)
        #expect(encryption.notice == TalkEncryption.youUnheard)
        encryption.track("TR_agent", local: false, failed: true)
        #expect(encryption.notice == TalkEncryption.agentUnheard)
        encryption.track("TR_agent", local: false, failed: false)
        #expect(encryption.notice == TalkEncryption.youUnheard)
        encryption.track("TR_mic", local: true, failed: false)
        #expect(encryption.notice == nil)
    }

    @Test func textThatWontDecryptStaysSaid() {
        var encryption = TalkEncryption()
        encryption.textFailedToDecrypt()
        encryption.track("TR_agent", local: false, failed: false)
        #expect(encryption.notice == TalkEncryption.agentUnheard)
    }
}

/// An encrypted group call's encryption as its screen says it
/// (docs/jamie-calls.md, "From a box"): who can't be heard, by the name they
/// joined with and in the order they failed, before that no one hears you,
/// before messages that won't read; a track that recovers clears its part.
struct CallEncryptionTests {
    @Test func saysWhoCantBeHeardFirstAndClearsWhatRecovers() {
        var encryption = CallEncryption()
        #expect(encryption.notice == nil)
        encryption.dataFailedToDecrypt()
        #expect(encryption.notice == "This call's encryption failed: some messages can't be read.")
        encryption.track("TR_mic", whose: .yours, failed: true)
        #expect(encryption.notice == "This call's encryption failed: no one can hear you.")
        encryption.track("TR_bob", whose: .theirs("Bob"), failed: true)
        encryption.track("TR_cam", whose: .theirs(" "), failed: true)
        encryption.track("TR_ann", whose: .theirs("Ann"), failed: true)
        encryption.track("TR_bob2", whose: .theirs("Bob"), failed: true)
        #expect(encryption.notice == "This call's encryption failed: you can't hear Bob, Ann, and someone.")
        for track in ["TR_bob", "TR_cam", "TR_ann", "TR_bob2"] { encryption.track(track, whose: .theirs(nil), failed: false) }
        #expect(encryption.notice == "This call's encryption failed: no one can hear you.")
        encryption.track("TR_mic", whose: .yours, failed: false)
        #expect(encryption.notice == "This call's encryption failed: some messages can't be read.")
    }

    /// A track that left the room never reports again: its failure goes with it.
    @Test func forgetsFailuresOfTracksGone() {
        var encryption = CallEncryption()
        encryption.track("TR_bob", whose: .theirs("Bob"), failed: true)
        encryption.track("TR_ann", whose: .theirs("Ann"), failed: true)
        encryption.keepTracks(["TR_ann"])
        #expect(encryption.notice == "This call's encryption failed: you can't hear Ann.")
        encryption.keepTracks([])
        #expect(encryption.notice == nil)
    }

    /// LiveKit plays a track in the clear on an encrypted call without a
    /// word: who publishes so is said, yours first of all; and on a call in
    /// the clear, that others encrypt it (its link posted without the key).
    @Test func saysWhoIsInTheClear() {
        var encryption = CallEncryption()
        encryption.published(clear: [.theirs("Bob"), .theirs(nil)], othersEncrypt: false)
        #expect(encryption.notice == "Bob and someone joined without encryption: what they say isn't private, and they can't hear the call.")
        encryption.track("TR_ann", whose: .theirs("Ann"), failed: true)
        #expect(encryption.notice == "This call's encryption failed: you can't hear Ann.")
        encryption.published(clear: [.yours, .theirs("Bob")], othersEncrypt: false)
        #expect(encryption.notice == "This call's encryption failed: what you say isn't private.")

        var clearCall = CallEncryption()
        clearCall.published(clear: [], othersEncrypt: true)
        #expect(clearCall.notice == "This call is encrypted, and this link has no key: join from the one that has it.")
        clearCall.published(clear: [], othersEncrypt: false)
        #expect(clearCall.notice == nil)
    }
}

/// What the call screen says, from the room's connection and the agent's
/// `lk.agent.state` (agents-js 1.x's states).
struct TalkPhaseTests {
    @Test(arguments: [
        (TalkPhase.Connection.connecting, false, nil, false, TalkPhase.connecting),
        (.connecting, true, nil, false, .reconnecting),
        (.reconnecting, true, "speaking", true, .reconnecting),
        (.connected, true, nil, false, .waiting(left: false)),
        (.connected, true, nil, true, .waiting(left: true)),
        (.connected, true, "", false, .gettingReady),
        (.connected, true, "initializing", false, .gettingReady),
        (.connected, true, "idle", false, .listening),
        (.connected, true, "listening", false, .listening),
        (.connected, true, "thinking", false, .thinking),
        (.connected, true, "speaking", false, .speaking),
        (.connected, true, "dancing", false, .gettingReady),
        (.disconnected, true, nil, true, .ended(connected: true)),
        (.disconnected, false, nil, false, .ended(connected: false)),
    ] as [(TalkPhase.Connection, Bool, String?, Bool, TalkPhase)])
    func saysWhatTheCallIsDoing(connection: TalkPhase.Connection, connectedOnce: Bool, agentState: String?,
                                agentSeen: Bool, phase: TalkPhase) {
        #expect(TalkPhase(connection: connection, connectedOnce: connectedOnce, agentState: agentState, agentSeen: agentSeen) == phase)
    }
}

/// Talk from the Apps row: the home is asked for a room, the room is
/// joined, and hanging up leaves it; a refusal is said in the home's words.
@MainActor
struct TalkStoreTests {
    private func home(answering status: Int = 200, _ body: String? = nil) async throws -> (HTTPStub, TalkHome) {
        let answer = body ?? talkAnswer()
        let stub = try await HTTPStub(status: status) { _ in answer }
        return (stub, try #require(TalkHome.development(url: "http://127.0.0.1:\(stub.port)", token: "t")))
    }

    @Test func joinsTheRoomTheHomeNamesAndLeavesItOnHangingUp() async throws {
        let (stub, home) = try await home()
        defer { stub.stop() }
        let rooms = Rooms()
        let talk = TalkStore(provider: rooms)
        talk.talk(to: home)
        #expect(talk.home == home)
        await talk.settled()
        let joined = try #require(rooms.joined.first)
        #expect(joined.ticket.room == talkRoom && joined.ticket.agent == "a-1")
        guard case .on(let media) = talk.state else {
            Issue.record("not on: \(talk.state)")
            return
        }
        #expect(media === joined)
        talk.hangUp()
        #expect(talk.home == nil)
        await talk.end()
        #expect(joined.left)
    }

    @Test func saysWhyItCouldNotStart() async throws {
        let (stub, home) = try await home(answering: 503, #"{"error":"no voice service configured"}"#)
        defer { stub.stop() }
        let rooms = Rooms()
        let talk = TalkStore(provider: rooms)
        talk.talk(to: home)
        await talk.settled()
        guard case .failed(let words) = talk.state else {
            Issue.record("not failed: \(talk.state)")
            return
        }
        #expect(words == "Could not start the call. Jamie can't take calls on 127.0.0.1 right now: no voice service configured.")
        #expect(rooms.joined.isEmpty)
    }

    /// Jamie's voice: the one kept on this device is asked for, the one the
    /// home says is in effect is shown, and the toggle keeps the other and
    /// tells the room.
    @Test func asksForTheKeptVoiceAndSwitchesItOnTheCall() async throws {
        let (stub, home) = try await home(answering: 200, talkAnswer(voice: "am_michael"))
        defer { stub.stop() }
        let defaults = try #require(UserDefaults(suiteName: "TalkStore.\(UUID())"))
        TalkVoice.male.store(in: defaults)
        let rooms = Rooms()
        let talk = TalkStore(provider: rooms, defaults: defaults)
        talk.talk(to: home)
        await talk.settled()
        let body = try #require(stub.requests.first.flatMap(HTTPStub.jsonBody(of:)))
        #expect(body["voice"] == "am_michael" && Data(base64Encoded: body["key"] ?? "")?.count == 32)
        let joined = try #require(rooms.joined.first)
        #expect(talk.voice == .male && joined.voices.isEmpty)
        talk.toggleVoice()
        #expect(talk.voice == .female && joined.voices == [.female])
        #expect(TalkVoice.stored(in: defaults) == .female)
        await talk.end()
    }

    /// A switch while still calling wins over the answer, which was for the
    /// voice asked before it, and is told to the room once joined.
    @Test func aSwitchWhileCallingIsToldOnceJoined() async throws {
        let (stub, home) = try await home(answering: 200, talkAnswer(voice: "af_heart"))
        defer { stub.stop() }
        let defaults = try #require(UserDefaults(suiteName: "TalkStore.\(UUID())"))
        let rooms = Rooms()
        let talk = TalkStore(provider: rooms, defaults: defaults)
        talk.talk(to: home)
        talk.toggleVoice()
        await talk.settled()
        let body = try #require(stub.requests.first.flatMap(HTTPStub.jsonBody(of:)))
        #expect(body["voice"] == "af_heart" && Data(base64Encoded: body["key"] ?? "")?.count == 32)
        #expect(talk.voice == .male && rooms.joined.first?.voices == [.male])
        #expect(TalkVoice.stored(in: defaults) == .male)
        await talk.end()
    }

    /// On a group call, Talk waits to be asked rather than leaving it.
    @Test func neverLeavesAGroupCallUnasked() async throws {
        let (stub, home) = try await home()
        defer { stub.stop() }
        let talk = TalkStore(provider: Rooms())
        talk.otherCall = { "#design" }
        talk.talk(to: home)
        guard case .failed(let words) = talk.state else {
            Issue.record("not failed: \(talk.state)")
            return
        }
        #expect(words.contains("#design"))
        #expect(stub.requests.isEmpty)
    }
}

/// A Talk call's words, kept as it ends in the account's own folder.
@MainActor
struct TalkHistoryTests {
    private let support = TempProfile()
    /// Laid out as the app's: `Peel/<profile>`, and beside `Peel` what earlier builds kept.
    private var profile: Profile { Profile(developmentAt: support.url.appending(path: "Peel/me")) }
    private var shared: URL { support.url.appending(path: "talk_history") }
    private let rooms = Rooms()

    /// One call to `home` in which the member says `words`, still on.
    private func call(_ talk: TalkStore, to home: TalkHome, saying words: String) async throws {
        talk.talk(to: home)
        await talk.settled()
        rooms.joined.last?.transcript.receive(words, stream: "s", sender: "m-1", attributes: [:], you: "m-1", yourTracks: [])
    }

    private func home() async throws -> (HTTPStub, TalkHome) {
        let stub = try await HTTPStub { _ in talkAnswer() }
        return (stub, try #require(TalkHome.development(url: "http://127.0.0.1:\(stub.port)", token: "t")))
    }

    /// A session as builds before 2026-12-30 wrote it.
    @discardableResult
    private func keepAsEarlierBuildsDid(_ words: String, on day: String) throws -> URL {
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let session = #"{"id":"\#(words)","homeId":"box:https://a.example","homeName":"a.example","date":"\#(day)T10:00:00Z","lines":[{"id":"you/1","speaker":"you","text":"\#(words)","isFinal":true}]}"#
        let file = shared.appending(path: "box_https___a.example_\(day)T10-00-00.000Z.json")
        try Data(session.utf8).write(to: file)
        return file
    }

    private func allow(_ permissions: Int, on url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    @Test func aCallIsKeptAsItEndsAndDeletedAlone() async throws {
        let (stub, home) = try await home()
        defer { stub.stop() }
        _ = try Storage(directory: profile.directory)
        let history = TalkHistoryStore(folder: profile.talkHistory)
        let talk = TalkStore(provider: rooms)
        talk.history = history
        for words in ["first", "second"] {
            try await call(talk, to: home, saying: words)
            talk.hangUp()
        }
        let kept = history.sessions(for: home.id)
        #expect(Set(kept.map(\.preview)) == ["first", "second"])
        history.delete(try #require(kept.first { $0.preview == "first" }))
        #expect(history.sessions(for: home.id).map(\.preview) == ["second"])
    }

    /// Also one still on, and what an earlier build kept outside the account's folder.
    @Test func forgettingTheAccountTakesItsConversations() async throws {
        let (stub, home) = try await home()
        defer { stub.stop() }
        var platform = Platform.stub()
        platform.calls = rooms
        let model = AppModel(platform: platform, profile: profile)
        await model.attach(try testEngine(try Storage(directory: profile.directory)))
        try await call(model.talk, to: home, saying: "ended")
        model.talk.hangUp()
        #expect(model.talk.history?.sessions(for: home.id).count == 1)
        try await call(model.talk, to: home, saying: "still on")
        try keepAsEarlierBuildsDid("earlier", on: "2026-12-01")
        try await model.forgetAccount()
        let left = try FileManager.default.subpathsOfDirectory(atPath: support.url.path)
        #expect(left == ["Peel"])
    }

    /// A folder that cannot be removed is reported, and keeps no other.
    @Test func whatForgetCannotRemoveKeepsNothingElse() throws {
        _ = try Storage(directory: profile.directory)
        try keepAsEarlierBuildsDid("earlier", on: "2026-12-01")
        try allow(0o500, on: shared)
        defer { try? allow(0o700, on: shared) }
        #expect(throws: (any Error).self) { try profile.delete() }
        #expect(!FileManager.default.fileExists(atPath: profile.directory.path))
    }

    /// Of what earlier builds kept, a file that is no session goes, and one
    /// that cannot be read now waits for the next time the account opens.
    @Test func whatCannotBeReadNowWaits() throws {
        _ = try Storage(directory: profile.directory)
        let history = TalkHistoryStore(folder: profile.talkHistory)
        let unreadable = try keepAsEarlierBuildsDid("mine", on: "2026-12-01")
        try Data("{".utf8).write(to: shared.appending(path: "damaged.json"))
        try allow(0, on: unreadable)
        history.take(from: shared) { .distantPast }
        #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path) == [unreadable.lastPathComponent])
        try allow(0o600, on: unreadable)
        history.take(from: shared) { .distantPast }
        #expect(history.sessions(for: "box:https://a.example").map(\.preview) == ["mine"])
        #expect(!FileManager.default.fileExists(atPath: shared.path))
    }

    /// What earlier builds kept for every account comes into this one's, but
    /// for what was said before it: on an account forgotten since. The account
    /// is as old as its oldest message (`oldest`), or as its folder where that
    /// is older, and not as old as what a tribe it joined sent it from before.
    @Test(arguments: [
        .fixture(chat: "02friend", timestamp: 1_794_700_800_000), // 2026-11-15
        .fixture(chat: "02tribe", fromMe: true, timestamp: 1_794_700_800_000),
        nil,
    ] as [Message?])
    func whatEarlierBuildsKeptComesIn(oldest: Message?) async throws {
        let storage = try Storage(directory: profile.directory)
        try storage.save([Tribe(pubkey: "02tribe")])
        var commit = Storage.Commit()
        commit.messages = [(.fixture(uuid: "before", chat: "02tribe", timestamp: 1_793_500_000_000), false, nil)]
        if let oldest {
            commit.messages.append((oldest, false, nil))
        } else {
            var made = URLResourceValues()
            made.creationDate = Date(millisecondsSince1970: 1_794_700_800_000)
            var folder = profile.directory
            try folder.setResourceValues(made)
        }
        try storage.apply(commit)
        try keepAsEarlierBuildsDid("another account's", on: "2026-11-08")
        try keepAsEarlierBuildsDid("mine", on: "2026-12-01")
        let model = AppModel(platform: .stub(), profile: profile)
        let engine = try testEngine(storage)
        await model.attach(engine)
        #expect(model.talk.history?.sessions(for: "box:https://a.example").map(\.preview) == ["mine"])
        #expect(!FileManager.default.fileExists(atPath: shared.path))
        await engine.close()
    }
}

extension TalkStore {
    /// Waits until a call is on, or could not start.
    fileprivate func settled() async {
        for _ in 0..<200 {
            if case .starting = state {} else { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out")
    }
}

/// Talk calls joined as the app would, recorded.
@MainActor
private final class Rooms: CallProvider {
    final class Room: TalkMedia {
        var transcript = TalkTranscript()
        let ticket: TalkTicket
        var left = false
        var voices: [TalkVoice] = []
        init(_ ticket: TalkTicket) { self.ticket = ticket }
        func leave() async { left = true }
        func setVoice(_ voice: TalkVoice) { voices.append(voice) }
    }

    var joined: [Room] = []

    func join(_ ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool, includePeelWindows: Bool) throws -> any OngoingCall {
        throw PeelError("no group calls here")
    }

    func talk(_ ticket: TalkTicket, home: TalkHome) throws -> any TalkMedia {
        let room = Room(ticket)
        joined.append(room)
        return room
    }
}

/// The call screen's waveform (`TalkWave`): bar heights from the mode, the
/// level and the time, and the level's smoothing.
struct TalkWaveTests {
    private let times = stride(from: 0.0, through: 3.0, by: 0.07).map { $0 }

    @Test func silenceIsLowBars() {
        for mode in [TalkWave.Mode.agent, .member] {
            for t in times {
                let bars = TalkWave.heights(mode, level: 0, time: t, reduceMotion: false)
                #expect(bars.count == TalkWave.barCount)
                #expect(bars.allSatisfy { $0 >= TalkWave.floor && $0 <= 0.2 })
            }
        }
    }

    @Test func aLoudVoiceIsTallBarsWithinBounds() {
        var tallest = 0.0
        for t in times {
            let bars = TalkWave.heights(.agent, level: 1, time: t, reduceMotion: false)
            #expect(bars.allSatisfy { $0 >= TalkWave.floor && $0 <= 1 })
            #expect(bars.max()! > 0.6)
            tallest = max(tallest, bars.max()!)
        }
        #expect(tallest > 0.95)
        // Past full scale is still within bounds.
        #expect(TalkWave.heights(.member, level: 5, time: 1, reduceMotion: false).allSatisfy { $0 <= 1 })
        // The bars do not move in lockstep.
        let bars = TalkWave.heights(.agent, level: 0.8, time: 0.9, reduceMotion: false)
        #expect(Set(bars).count > 3)
    }

    @Test func loudnessFromRMS() {
        #expect(TalkWave.loudness(rms: 0) == 0)
        #expect(TalkWave.loudness(rms: 0.001) == 0)  // -60 dBFS
        #expect(TalkWave.loudness(rms: 0.5) == 1)  // -6 dBFS
        let speech = TalkWave.loudness(rms: 0.05)  // -26 dBFS
        #expect(speech > 0.5 && speech < 0.8)
    }

    @Test func smoothingRisesFastAndFallsSlowly() {
        var rising = LevelSmoother.lively()
        for _ in 0 ..< 3 { rising.update(toward: 1, dt: 1 / 30) }
        #expect(rising.value > 0.9)
        var falling = LevelSmoother.lively(from: 1)
        for _ in 0 ..< 3 { falling.update(toward: 0, dt: 1 / 30) }
        #expect(falling.value > 0.6)
        for _ in 0 ..< 30 { falling.update(toward: 0, dt: 1 / 30) }
        #expect(falling.value < 0.05)
        // With Reduce Motion it is slow both ways.
        var calm = LevelSmoother.calm()
        for _ in 0 ..< 3 { calm.update(toward: 1, dt: 1 / 30) }
        #expect(calm.value < 0.2)
    }

    @Test func reduceMotionHoldsTheBarsStill() {
        let modes: [TalkWave.Mode] = [.agent, .member, .thinking, .breathing, .muted, .still]
        for mode in modes {
            let first = TalkWave.heights(mode, level: 0.6, time: 0, reduceMotion: true)
            for t in times {
                #expect(TalkWave.heights(mode, level: 0.6, time: t, reduceMotion: true) == first)
            }
        }
        // Only their size follows the level.
        let quiet = TalkWave.heights(.agent, level: 0.2, time: 0, reduceMotion: true)
        let loud = TalkWave.heights(.agent, level: 0.9, time: 0, reduceMotion: true)
        #expect(zip(quiet, loud).allSatisfy { $0 < $1 })
    }

    @Test func eachPhaseHasItsShape() {
        #expect(TalkWave.Mode(phase: nil, muted: false) == .breathing)
        #expect(TalkWave.Mode(phase: .connecting, muted: false) == .breathing)
        #expect(TalkWave.Mode(phase: .waiting(left: false), muted: false) == .breathing)
        #expect(TalkWave.Mode(phase: .listening, muted: false) == .member)
        #expect(TalkWave.Mode(phase: .listening, muted: true) == .muted)
        #expect(TalkWave.Mode(phase: .speaking, muted: true) == .agent)
        #expect(TalkWave.Mode(phase: .thinking, muted: false) == .thinking)
        #expect(TalkWave.Mode(phase: .waiting(left: true), muted: false) == .still)
        #expect(TalkWave.Mode(phase: .ended(connected: true), muted: false) == .still)

        // Thinking: a wave travels across, its crest moving on.
        let crest = { (t: Double) in TalkWave.heights(.thinking, level: 0, time: t, reduceMotion: false).enumerated().max { $0.element < $1.element }!.offset }
        #expect(crest(0) != crest(0.25))
        // Breathing: every bar in step, slowly up and down.
        let low = TalkWave.heights(.breathing, level: 0, time: 1.95, reduceMotion: false)
        let high = TalkWave.heights(.breathing, level: 0, time: 0.65, reduceMotion: false)
        #expect(zip(low, high).allSatisfy { $0 < $1 })
        #expect(high.max()! < 0.5)
        // Muted: low and flat, whatever the level.
        #expect(TalkWave.heights(.muted, level: 1, time: 0.4, reduceMotion: false) == Array(repeating: TalkWave.floor, count: TalkWave.barCount))
        // Still: the same at any time.
        #expect(TalkWave.heights(.still, level: 1, time: 0, reduceMotion: false) == TalkWave.heights(.still, level: 0, time: 2, reduceMotion: false))
    }

    @Test func theAnimatorGlidesBetweenPhases() {
        var animator = TalkWave.Animator()
        let flat = animator.step(.muted, heard: 0, time: 0, dt: 0, reduceMotion: false)
        #expect(flat.allSatisfy { $0 == TalkWave.floor })
        // A loud word lifts the bars within a few frames.
        var bars = flat
        for frame in 1 ... 6 { bars = animator.step(.agent, heard: 1, time: Double(frame) / 30, dt: 1 / 30, reduceMotion: false) }
        #expect(bars.max()! > 0.6)
        // Muted again: they ease down, not at once.
        let next = animator.step(.muted, heard: 1, time: 0.25, dt: 1 / 30, reduceMotion: false)
        #expect(next.max()! > TalkWave.floor + 0.1)
    }
}
