import Foundation
import Testing
@testable import PeelCore

struct CallChatWireTests {
    private func incoming(_ json: String) -> CallChatWire.Incoming? { CallChatWire.decode(Data(json.utf8)) }

    @Test func encodesTheFourFieldsTheOtherClientsRead() throws {
        let data = CallChatWire.encode(
            id: "abc", timestamp: Date(timeIntervalSince1970: 1_730_000_000.5), text: "hi", sender: "Alex"
        )
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["id", "timestamp", "message", "sender"])
        #expect(object["id"] as? String == "abc")
        #expect(object["message"] as? String == "hi")
        #expect(object["sender"] as? String == "Alex")
        #expect((object["timestamp"] as? NSNumber)?.int64Value == 1_730_000_000_500)
        // What Peel sends, Peel reads back.
        #expect(CallChatWire.decode(data) == .message(CallChatMessage(
            id: "abc", timestamp: Date(timeIntervalSince1970: 1_730_000_000.5), text: "hi", sender: "Alex"
        )))
    }

    @Test func readsAPersonsMessage() {
        let sample = #"{"id":"1","timestamp":1730000000000,"message":"hi","sender":"Alex"}"#
        #expect(incoming(sample) == .message(CallChatMessage(
            id: "1", timestamp: Date(timeIntervalSince1970: 1_730_000_000), text: "hi", sender: "Alex"
        )))
    }

    @Test func aMessageWithNoSenderIsJamies() throws {
        let sample = #"{"id":"2","timestamp":1730000001000,"message":"Three tasks merged.\n\n- [Notes](https://x.test/n)"}"#
        guard case .message(let message)? = incoming(sample) else {
            Issue.record("not a message")
            return
        }
        #expect(message.sender == nil)
        #expect(message.isFromJamie)
        #expect(message.text == "Three tasks merged.\n\n- [Notes](https://x.test/n)")
    }

    @Test func readsAStatusRowAsNoMessage() {
        let sample = #"{"id":"3","timestamp":1730000002000,"status":"processing","intent":"thinking","message":"Thinking…"}"#
        #expect(incoming(sample) == .status(id: "3"))
    }

    @Test func readsASpokenCommandAsThePersonsRow() {
        let sample = #"{"id":"4","timestamp":1730000003000,"message":"what shipped","sender":"Sam","voice":true}"#
        guard case .message(let message)? = incoming(sample) else {
            Issue.record("not a message")
            return
        }
        #expect(message.sender == "Sam")
        #expect(message.isVoice)
        #expect(!message.isFromJamie)
    }

    @Test(arguments: [
        #"{"type":"tts-toggle"}"#,
        "not json",
        #"{"id":"5","timestamp":1,"message":"   \n","sender":"Sam"}"#,
        #"{"id":"6","timestamp":1,"message":"","sender":"Sam"}"#,
    ])
    func ignoresWhatIsNotAMessage(json: String) {
        #expect(incoming(json) == nil)
    }

    @Test(arguments: ["@Jamie hi", "hey @jamie", "x\n@JAMIE", "@jamie"])
    func seesAMentionOfJamie(text: String) {
        #expect(CallChatWire.mentionsJamie(text))
    }

    @Test(arguments: ["jamie", "email@jamie.com", "@jamiex", "hi @jamie_ok"])
    func seesNoMentionInOtherText(text: String) {
        #expect(!CallChatWire.mentionsJamie(text))
    }

    @Test(arguments: [
        ("@", "@Jamie "), ("@j", "@Jamie "), ("@JAM", "@Jamie "), ("@jamie", "@Jamie "),
        ("hi @ja", "hi @Jamie "), ("a\n@Ja", "a\n@Jamie "),
    ])
    func tabCompletesAStartedMention(text: String, completed: String) {
        #expect(CallChatWire.completingJamie(text) == completed)
    }

    @Test(arguments: ["", "hi", "@Jamie ", "@jamiex", "@bob", "email@j", "hi @ ", "@ja me"])
    func tabLeavesOtherTextAlone(text: String) {
        #expect(CallChatWire.completingJamie(text) == nil)
    }

    // MARK: Jamie's voice (sphinx-voice src/agent.ts)

    /// sphinx-voice sets the voice to `enabled` only when it is a JSON
    /// boolean; anything else flips it.
    @Test(arguments: [true, false])
    func theVoiceToggleSetsWhatItSays(on: Bool) throws {
        let data = CallChatWire.voice(on: on)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["type", "enabled"])
        #expect(object["type"] as? String == "tts-toggle")
        let enabled = try #require(object["enabled"] as? NSNumber)
        #expect(CFGetTypeID(enabled) == CFBooleanGetTypeID())
        #expect(enabled.boolValue == on)
        // Another client that gets it shows no row.
        #expect(CallChatWire.decode(data) == nil)
    }

    /// The leave request is `{"type":"leave"}` and shows no row.
    @Test func theLeaveRequestSaysLeave() throws {
        let data = CallChatWire.leave()
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.count == 1 && object["type"] as? String == "leave")
        #expect(CallChatWire.decode(data) == nil)
    }

    @Test(arguments: [
        ("Jamie", ["tts": "off"], true, false),
        (" jamie ", ["tts": "on"], true, true),
        // A person called Jamie, and someone else.
        ("Jamie", [:], false, false),
        ("Alex", ["tts": "off"], false, false),
        (nil, ["tts": "on"], false, true),
    ] as [(String?, [String: String], Bool, Bool)])
    func jamieIsTheAgentAndSpeaksOnlyWhenOn(name: String?, attributes: [String: String], jamie: Bool, speaks: Bool) {
        #expect(CallChatWire.isJamie(name: name, attributes: attributes) == jamie)
        #expect(CallChatWire.jamieSpeaks(attributes) == speaks)
    }

    // MARK: strut's entries (sphinx-voice plans/call-artifacts.md)

    private func reply(_ entries: String, workspace: String = "acme") -> String {
        #"{"id":"r1","timestamp":1730000000000,"message":"Here.","strut":{"workspace":""# + workspace
            + #"","artifacts":["# + entries + "]}}"
    }

    private func artifacts(_ json: String, fromJamie: Bool = true) -> [AgentArtifact] {
        guard case .message(let message)? = CallChatWire.decode(Data(json.utf8), fromJamie: fromJamie) else { return [] }
        return message.artifacts
    }

    @Test func resolvesEachEntryAgainstTheWorkspace() {
        let read = artifacts(reply(#"""
            {"id":"plan","kind":"markdown","title":"Plan","label":"Plan","url":"/jobs/j-41/files/plan.md"},
            {"id":"ui","kind":"app","title":"Bench","url":"/apps/bench/v3/files/dist/index.html","app":{"name":"bench","version":"v3"}},
            {"id":"live","kind":"app","title":"Board","app":{"name":"hive/board"}},
            {"id":"shot","kind":"image","title":"Shot","peer":"web","job":"peer/j-7","path":"shots/a b.png"},
            {"id":"far","title":"Far","peer":"web","via":"billing","job":"j-9","path":"/r.md"},
            {"id":"pr","kind":"pull_request","title":"Fix login","url":"https://github.com/acme/web/pull/12"}
            """#))
        #expect(read.map(\.handle) == [
            .file("/peers/acme/jobs/j-41/files/plan.md"),
            .app("@acme/bench@v3"),
            .app("@acme/hive/board"),
            .file("/peers/acme/peers/web/jobs/peer%2Fj-7/files/shots/a%20b.png"),
            .file("/peers/acme/peers/web/peers/billing/jobs/j-9/files/r.md"),
            nil,
        ])
        #expect(read.first?.label == "Plan" && read.first?.url == nil)
        #expect(read.last?.url == URL(string: "https://github.com/acme/web/pull/12"))
        // The org's own strut is one hop nearer.
        #expect(read[4].handle?.onOrg?.value == "/peers/web/peers/billing/jobs/j-9/files/r.md")
    }

    @Test func opensNothingItCannotName() {
        let read = artifacts(reply(#"""
            {"id":"up","title":"Up","peer":"web","job":"j","path":"../secrets.json"},
            {"id":"bad","title":"Bad","peer":"a/b","job":"j","path":"x.md"},
            {"id":"peerapp","kind":"app","title":"Peer app","peer":"web","app":{"name":"bench"}},
            {"id":"host","title":"Host","url":"//evil.example/jobs/j/files/x"},
            {"id":"route","title":"Route","url":"/workflows/job/runs/r1"}
            """#))
        #expect(read.map(\.title) == ["Up", "Bad", "Peer app", "Host", "Route"])
        #expect(read.allSatisfy { $0.handle == nil && $0.url == nil })
        #expect(artifacts(reply(#"{"id":"x","title":"X","url":"/jobs/j/files/x"}"#, workspace: "../x")).first?.handle == nil)
    }

    @Test func readsAnAppByItsDocumentLink() {
        let read = artifacts(reply(#"""
            {"id":"a","kind":"app","title":"Canvas","url":"/apps/infinite-canvas/v21/files/dist/index.html"},
            {"id":"b","kind":"app","title":"Active","url":"/apps/tools%2Fboard/files/dist/index.html"},
            {"id":"c","kind":"app","title":"Other file","url":"/apps/infinite-canvas/v21/files/data.json"},
            {"id":"d","kind":"app","title":"Bad name","url":"/apps/bad%20name/v1/files/dist/index.html"}
            """#, workspace: "hive"))
        #expect(read.map(\.handle) == [.app("@hive/infinite-canvas@v21"), .app("@hive/tools/board"), nil, nil])
    }

    @Test func readsStrutOnlyFromJamieAndNeverLosesTheMessage() {
        let entry = #"{"id":"plan","title":"Plan","url":"/jobs/j/files/plan.md"}"#
        #expect(artifacts(reply(entry)).count == 1)
        #expect(artifacts(reply(entry), fromJamie: false).isEmpty)
        for strut in [#""x""#, "{}", #"{"workspace":"acme","artifacts":"x"}"#, #"{"workspace":"acme","artifacts":[{"id":"no-title"}]}"#] {
            let json = #"{"id":"r1","timestamp":1730000000000,"message":"Here.","strut":"# + strut + "}"
            guard case .message(let message)? = incoming(json) else { Issue.record(Comment(rawValue: strut)); continue }
            #expect(message.text == "Here." && message.artifacts.isEmpty)
        }
    }

    // MARK: A box's entries (strut's plans/tribe-cards-from-a-box.md §2, §3)

    private static let box = URL(string: "https://strut.acme.example")!

    /// A tribe's post's `strut` from a box (`Message.strutEntries` reads it so).
    private func boxEntries(_ entries: String, fields: String = #""box":"https://strut.acme.example""#) -> [AgentArtifact] {
        CallChatWire.artifacts(JSONValue(text: "{" + fields + #","artifacts":["# + entries + "]}"), box: true)
    }

    /// Each row of the plan's table: what the box's own UI shows, on that box.
    @Test(arguments: [
        // An app by name, pinned to a version or not, and by its document link.
        (#"{"id":"b","kind":"app","title":"Board","app":{"name":"acme/board","version":"v3"}}"#, AgentArtifact.Handle.app("acme/board@v3")),
        (#"{"id":"b","kind":"app","title":"Board","app":{"name":"board"}}"#, .app("board")),
        (#"{"id":"c","kind":"app","title":"Canvas","url":"/apps/infinite-canvas/v21/files/dist/index.html"}"#, .app("infinite-canvas@v21")),
        // A job's file and a run's artifact, as their urls name them.
        (#"{"id":"plan","kind":"markdown","title":"Plan","url":"/jobs/j7/files/plan.md"}"#, .file("/jobs/j7/files/plan.md")),
        (#"{"id":"shot","kind":"image","title":"Shot","url":"/artifacts/r1/shot.png"}"#, .file("/artifacts/r1/shot.png")),
        // A peer's file, and one through its `via`, each segment encoded.
        (#"{"id":"brief","title":"Brief","peer":"openlaw","job":"j9","path":"brief.md"}"#, .file("/peers/openlaw/jobs/j9/files/brief.md")),
        (#"{"id":"far","title":"Far","peer":"openlaw","via":"billing","job":"peer/j-9","path":"a b/r.md"}"#,
         .file("/peers/openlaw/peers/billing/jobs/peer%2Fj-9/files/a%20b/r.md")),
    ] as [(String, AgentArtifact.Handle)])
    func aBoxsEntryIsShownOnTheBox(entry: String, shown: AgentArtifact.Handle) {
        #expect(boxEntries(entry).map(\.handle) == [.box(Self.box, shown)])
    }

    /// Anything else in a box's post opens nothing on the box: its title,
    /// and an https link as any link in a message.
    @Test func aBoxsEntryOpensNothingElse() {
        let read = boxEntries(#"""
            {"id":"pr","kind":"pull_request","title":"PR","url":"https://github.com/acme/web/pull/12"},
            {"id":"abs","title":"Absolute","url":"https://strut.acme.example/jobs/j/files/x"},
            {"id":"host","title":"Host","url":"//evil.example/jobs/j/files/x"},
            {"id":"up","title":"Up","url":"/jobs/j/files/../../secrets"},
            {"id":"upenc","title":"Up encoded","url":"/jobs/j/files/%2E%2E/x"},
            {"id":"route","title":"Route","url":"/workflows/job/runs/r1"},
            {"id":"through","title":"Through","url":"/peers/openlaw/jobs/j/files/x"},
            {"id":"query","title":"Query","url":"/jobs/j/files/x?key=1"},
            {"id":"peerup","title":"Peer up","peer":"web","job":"j","path":"../secrets.json"},
            {"id":"badpeer","title":"Bad peer","peer":"a/b","job":"j","path":"x.md"},
            {"id":"badvia","title":"Bad via","peer":"web","via":"..","job":"j","path":"x.md"},
            {"id":"peerapp","kind":"app","title":"Peer app","peer":"web","app":{"name":"bench"}},
            {"id":"orgapp","kind":"app","title":"Org app","app":{"name":"@acme/board"}},
            {"id":"badapp","kind":"app","title":"Bad app","app":{"name":"bad name"}},
            {"id":"badversion","kind":"app","title":"Bad version","app":{"name":"board","version":"latest"}},
            {"id":"docorg","kind":"app","title":"Doc org","url":"/apps/%40acme%2Fboard/files/dist/index.html"},
            {"id":"nlapp","kind":"app","title":"Newline app","app":{"name":"board\n","version":"v3"}},
            {"id":"nlversion","kind":"app","title":"Newline version","app":{"name":"board","version":"v3\n"}},
            {"id":"nljob","title":"Newline job","peer":"web","job":"j\n","path":"x.md"},
            {"id":"nlpeer","title":"Newline peer","peer":"web\n","job":"j","path":"x.md"}
            """#)
        #expect(read.count == 20)
        #expect(read.allSatisfy { $0.handle == nil })
        #expect(read.compactMap(\.url) == ["https://github.com/acme/web/pull/12", "https://strut.acme.example/jobs/j/files/x"].compactMap(URL.init))
    }

    /// A post names a workspace, as older posts do, or a box: the workspace
    /// wins; with neither, or a box Peel would never link to, no entry is
    /// read. The box is read as a box's link is (`Seller.base`). A call's
    /// chat reads no box.
    @Test func aPostIsReadOnItsOrgOrItsBox() {
        let plan = #"{"id":"plan","title":"Plan","url":"/jobs/j7/files/plan.md"}"#
        #expect(boxEntries(plan, fields: #""workspace":"acme","box":"https://strut.acme.example""#).map(\.handle)
                == [.file("/peers/acme/jobs/j7/files/plan.md")])
        #expect(boxEntries(plan, fields: #""box":"https://strut.acme.example/lab//""#).map(\.handle)
                == [.box(URL(string: "https://strut.acme.example/lab")!, .file("/jobs/j7/files/plan.md"))])
        let call = #"{"id":"r1","timestamp":1730000000000,"message":"Here.","strut":{"box":"https://strut.acme.example","artifacts":["#
        #expect(artifacts(call + plan + "]}}").isEmpty)
        for fields in [#""run":"r1""#, #""box":7"#, #""box":"strut.acme.example""#, #""box":"ftp://strut.acme.example""#,
                       #""box":"http://strut.acme.example""#, #""box":"https://ada@strut.acme.example""#, #""box":"https:///jobs""#] {
            #expect(boxEntries(plan, fields: fields).isEmpty, Comment(rawValue: fields))
        }
    }

    @Test func showsTheLinkListOnlyWhenNoArtifactLinesStandForIt() {
        let text = "Here's the plan.\n\n- [Plan](https://hive.example/p)\n* [Fix](https://github.com/a/b/pull/1)\n- not a link\n- [Inline](https://x.example) and more"
        let plan = AgentArtifact(id: "plan", title: "Plan")
        let with = CallChatMessage(id: "r", timestamp: .now, text: text, sender: nil, artifacts: [plan])
        #expect(with.shownText == "Here's the plan.\n\n- not a link\n- [Inline](https://x.example) and more")
        #expect(CallChatMessage(id: "r", timestamp: .now, text: text, sender: nil).shownText == text)
        #expect(CallChatMessage(id: "r", timestamp: .now, text: "- [Plan](https://hive.example/p)", sender: nil, artifacts: [plan]).shownText.isEmpty)
    }
}

struct CallChatLogTests {
    private func message(_ id: String, sender: String? = "Alex") -> CallChatMessage {
        CallChatMessage(id: id, timestamp: Date(timeIntervalSince1970: 1_730_000_000), text: "text \(id)", sender: sender)
    }

    @Test func aStatusRowSetsThinkingAndIsNeverStored() {
        var log = CallChatLog()
        let row = log.receive(.status(id: "s"))
        #expect(row == nil)
        #expect(log.jamieThinking)
        #expect(log.rows.isEmpty)
    }

    @Test func theNextMessageFromJamieClearsThinking() {
        var log = CallChatLog()
        log.receive(.status(id: "s"))
        log.receive(.message(message("p")))
        #expect(log.jamieThinking, "a person's message does not end it")
        let row = log.receive(.message(message("j", sender: nil)))
        #expect(!log.jamieThinking)
        let fromJamie = row.map { log.isFromJamie($0) }
        #expect(fromJamie == true)
        #expect(log.rows.map(\.id) == ["p", "j"])
    }

    @Test func stopThinkingIgnoresATimerForAnEarlierStatusRow() {
        var log = CallChatLog()
        log.receive(.status(id: "a"))
        let first = log.thinkingSerial
        log.receive(.status(id: "b"))
        log.stopThinking(ifSerial: first)
        #expect(log.jamieThinking)
        log.stopThinking(ifSerial: log.thinkingSerial)
        #expect(!log.jamieThinking)
    }

    @Test func aRepeatedIdIsIgnored() {
        var log = CallChatLog()
        let first = log.receive(.message(message("1")))
        let repeated = log.receive(.message(message("1")))
        let added = log.appendLocal(message("1"))
        #expect(first != nil)
        #expect(repeated == nil)
        #expect(!added)
        #expect(log.rows.count == 1)
    }

    @Test func keepsTheNewestFiveHundred() {
        var log = CallChatLog()
        for index in 0..<(CallChatLog.cap + 20) { log.receive(.message(message("\(index)"))) }
        #expect(log.rows.count == CallChatLog.cap)
        #expect(log.rows.first?.id == "20")
        #expect(log.rows.last?.id == "\(CallChatLog.cap + 19)")
    }

    @Test func aLocalSendIsMineAndCanFailAndRetry() {
        var log = CallChatLog()
        log.appendLocal(message("m"))
        #expect(log.rows.first?.isMine == true)
        log.mark(id: "m", failed: true)
        #expect(log.rows.first?.failed == true)
        log.mark(id: "m", failed: false)
        #expect(log.rows.first?.failed == false)
    }
}
