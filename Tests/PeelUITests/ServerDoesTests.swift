import CryptoKit
import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The assistant asking for a change, against a store on loopback and a
/// stand-in for the runner behind it (`LookFixture`): nothing is done that the
/// person did not read and sign, and the assistant always hears how it ended.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ServerDoesTests {
    typealias F = RunFixture
    typealias L = LookFixture

    private struct Mac { let does: ServerDoes, approvals: RunApprovals, server: RunServer, store: RunStoreStub }

    private let presence = F.Presence()
    private static let open = #"{"action":"open-channel","input":\#(F.openInput)}"#
    private static let done = LookReply.done(Data(#"{"dry":true}"#.utf8))

    /// This Mac with a server; with `beside`, that one's Mac with one more.
    private func mac(_ name: String = "lsp", beside: Mac? = nil, _ change: (inout F) -> Void = { _ in }) async throws -> Mac {
        let store = try await RunStoreStub()
        store.objects.withLock { $0 = L.objects() }
        let approvals = beside?.approvals ?? RunApprovals()
        let keeper = FileApprovalKey(file: F.Item(F.mine.rawRepresentation), checker: presence)
        let server = approvals.add(RunServer(id: name, name: name, kept: F.Item(), approvalKey: keeper))
        approvals.open(keeper: keeper)
        server.door = store.door
        var fixture = F(date: Date())
        fixture.pass = 1
        change(&fixture)
        try server.set(fixture.approval, server: "lsp")
        return Mac(does: beside?.does ?? ServerDoes(approvals), approvals: approvals, server: server, store: store)
    }

    /// The runner, for as long as `body` goes on.
    private func running<T>(_ store: RunStoreStub, _ body: () async throws -> T) async rethrows -> T {
        let runner = Task.detached {
            while !Task.isCancelled {
                L.run(store)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { runner.cancel() }
        return try await body()
    }

    private func ask(_ mac: Mac, _ text: String = open, turn: String = UUID().uuidString, more: String = "") async -> LookReply {
        await mac.does.reply(Data((text.dropLast() + #","turn":"\#(turn)"\#(more)}"#).utf8))
    }

    /// What is on screen, once it can be read.
    @discardableResult private func shown(_ mac: Mac) async throws -> RunReview {
        while true {
            if case .asking(let review, nil) = mac.approvals.stage { return review }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func proposals(_ mac: Mac) -> [String] { mac.store.objects.withLock { $0.keys.filter { $0.contains("/proposals/") } } }

    @Test func approvedOnceItIsDoneOnceAndItsAnswerComesBack() async throws {
        let mac = try await mac()
        try await running(mac.store) {
            async let reply = ask(mac)
            let review = try await shown(mac)
            #expect(review.title == "Open a channel of \(100_000.formatted()) sats" && review.effects == ["Opens a channel (cln/open)"])
            #expect(mac.approvals.isAssistants && mac.store.requests.isEmpty && presence.reasons.isEmpty)
            mac.approvals.approve()
            #expect(await reply == Self.done)
        }
        // Nothing left on screen: the assistant says how it went.
        #expect(mac.approvals.stage == nil && !mac.approvals.isAssistants)
        #expect(mac.store.requests.count == 1 && presence.reasons.count == 1)
        // The next one is asked for again.
        async let next = ask(mac)
        try await shown(mac)
        mac.approvals.decline()
        #expect(await next == .denied && mac.store.requests.count == 1)
    }

    @Test func aNoSignsNothingAndHoldsForTheTurn() async throws {
        let mac = try await mac()
        async let reply = ask(mac, turn: "a")
        try await shown(mac)
        mac.approvals.decline()
        #expect(await reply == .denied)
        let asked = proposals(mac).count
        #expect(await ask(mac, turn: "a") == .denied)
        #expect(await ask(mac, turn: "b", more: #","wake":true"#) == .denied)
        #expect(mac.approvals.stage == nil && proposals(mac).count == asked)
        #expect(mac.store.requests.isEmpty && presence.reasons.isEmpty)
        while !mac.store.objects.withLock({ $0.keys.contains { $0.contains("/declined/") } }) { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func nobodyThere() async throws {
        let mac = try await mac()
        mac.does.patience = .milliseconds(300)
        #expect(await ask(mac) == .unanswered)
        #expect(mac.approvals.stage == nil && mac.store.requests.isEmpty)
    }

    /// Refused before anyone is asked: a look, one there is none of, a value
    /// outside its limits, and one this Mac's code does not cover.
    @Test func whatCannotBeDoneIsNeverAskedAbout() async throws {
        let mac = try await mac()
        for asked in [#"{"action":"list-beds"}"#, #"{"action":"watch"}"#, #"{"action":"nope"}"#, #"{"action":"open-channel"}"#,
                      #"{"action":"open-channel","input":{"id":"02abcd","sats":1,"feerate":"normal"}}"#,
                      #"{"action":"open-channel","input":\#(F.openInput),"approved":true}"#, #"{"question":"list-beds"}"#] {
            guard case .failed = await ask(mac, asked) else { Issue.record("taken: \(asked)"); continue }
        }
        #expect(mac.approvals.stage == nil && proposals(mac).isEmpty)
        for change in [{ $0.levels = ["look"] }, { $0.workflows = ["list-beds"] }] as [(inout F) -> Void] {
            let mac = try await self.mac("lsp", change)
            guard case .failed(let why) = await ask(mac) else { Issue.record("taken"); continue }
            #expect(why.contains("open-channel") && mac.approvals.stage == nil && proposals(mac).isEmpty)
        }
    }

    /// A change is for the server it names, by its name on this Mac, and a no there is none elsewhere.
    @Test func ofSeveralItIsTheOneNamed() async throws {
        let first = try await mac(), second = try await mac("Shop", beside: first)
        #expect(await ask(first) == .failed("Say which server: lsp, Shop."))
        #expect(first.approvals.stage == nil && proposals(first).isEmpty && proposals(second).isEmpty)
        async let no = ask(first, turn: "a", more: #","server":"lsp""#)
        let one = try await shown(first).shownServer
        #expect(one == "lsp")
        first.approvals.decline()
        #expect(await no == .denied)
        try await running(second.store) {
            async let reply = ask(first, turn: "a", more: #","server":"Shop""#)
            let other = try await shown(first).shownServer
            #expect(other == "Shop (lsp)")
            first.approvals.approve()
            #expect(await reply == Self.done)
        }
        #expect(first.store.requests.isEmpty && second.store.requests.count == 1)
    }

    /// The server is removed while its request is read: the window goes, and nothing is sent.
    @Test func removedWhileItIsRead() async throws {
        let mac = try await mac()
        async let reply = ask(mac)
        try await shown(mac)
        try mac.approvals.remove(mac.server.id, andKey: true)
        #expect(await reply == .unanswered && mac.approvals.stage == nil && mac.store.requests.isEmpty)
    }

    /// The list says what it can do, but only what the person can approve.
    @Test func theListNamesWhatItCanDo() async throws {
        func actions(_ mac: Mac) async throws -> [SignedJSON] {
            guard case .done(let data) = await mac.approvals.reply(Data("{}".utf8)) else { throw PeelError("no list") }
            return try #require(SignedJSON(data).object?["servers"]?.array?.first?.object?["actions"]?.array)
        }
        let all = try await actions(mac()), none = try await actions(mac { $0.levels = ["look"] })
        #expect(all.map { $0.object?["name"] } == [.string("open-channel")])
        #expect(all[0].object?["does"] == .array([.string("Opens a channel (cln/open)")]))
        #expect(none.isEmpty)
    }

    /// Anyone let in to the server can write in its store: what is shown and signed is what the assistant asked for here.
    @Test func whatTheStoreHoldsInItsPlaceIsNeverShown() async throws {
        let mac = try await mac()
        let other = F(date: Date()).draft(F.openChannel, #"{"id":"666666","sats":5000000,"feerate":"urgent"}"#)
        let swapping = Task.detached { [store = mac.store] in
            while !Task.isCancelled {
                store.objects.withLock { objects in for key in objects.keys where key.contains("/proposals/") { objects[key] = other } }
                await Task.yield()
            }
        }
        defer { swapping.cancel() }
        try await running(mac.store) {
            async let reply = ask(mac)
            let values = try await shown(mac).values
            #expect(values.contains { $0.text == "02abcd" })
            mac.approvals.approve()
            #expect(await reply == Self.done)
        }
        let sent = try #require(mac.store.objects.withLock { $0.first { $0.key.contains("/requests/") }?.value })
        #expect(try RunSigned(sent).action.body.object?["input"] == F.json(F.openInput))
    }

    /// What the person is reading is never replaced, by the assistant or for it.
    @Test func itWaitsForWhatIsOnScreen() async throws {
        let mac = try await mac()
        mac.store.objects.withLock { $0["servers/lsp/proposals/\(F.proposal).json"] = F(date: Date()).draft(F.openChannel, F.openInput) }
        mac.approvals.take(F.link())
        let theirs = try await shown(mac)
        async let reply = ask(mac)
        while proposals(mac).count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(mac.approvals.stage == .asking(theirs, problem: nil) && !mac.approvals.isAssistants)
        mac.approvals.decline()
        let mine = try await shown(mac)
        #expect(mine.id != theirs.id && mac.approvals.isAssistants)
        // Nor by a link meanwhile.
        mac.approvals.take(F.link())
        #expect(mac.approvals.isAssistants)
        mac.approvals.decline()
        #expect(await reply == .denied)
    }

    /// Approved, and then no word: never told as not done, or it is asked for twice.
    @Test func noAnswerIsNeverANo() async throws {
        let mac = try await mac()
        mac.does.answers = .milliseconds(700)
        async let silent = ask(mac)
        try await shown(mac)
        mac.approvals.approve()
        #expect(await silent == .failed(LookProblem.unsure.description))
        // Nor is one only a stranger answered.
        async let forged = ask(mac)
        try await shown(mac)
        let before = Set(mac.store.requests)
        mac.approvals.approve()
        while Set(mac.store.requests) == before { try await Task.sleep(for: .milliseconds(5)) }
        let id = String(Set(mac.store.requests).subtracting(before).first!.split(separator: "/").last!.dropLast(5))
        mac.store.objects.withLock { $0["servers/lsp/results/\(id).json"] = L.signed("result", .object(["id": .string(id), "status": .string("done")]), by: F.stranger) }
        #expect(await forged == .failed(LookProblem.unsure.description))
    }

    @Test func whatFailedHalfwaySaysSo() async throws {
        for (status, says) in [("failed", "part of it may have been done"), ("unknown", "part of it may have been done"), ("refused", "did not do it")] {
            let mac = try await mac()
            async let reply = ask(mac)
            try await shown(mac)
            mac.approvals.approve()
            while mac.store.requests.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            let id = String(mac.store.requests[0].split(separator: "/").last!.dropLast(5))
            mac.store.objects.withLock {
                $0["servers/lsp/results/\(id).json"] = L.signed("result", .object([
                    "id": .string(id), "status": .string(status), "error": .object(["code": .string("no_peer"), "message": .string("Not connected.")]),
                ]))
            }
            guard case .failed(let why) = await reply else { Issue.record("done"); continue }
            #expect(why.contains(says) && why.contains("no_peer: Not connected."))
        }
    }

    /// The store went away: the window stays for the person, and the assistant is told nobody knows.
    @Test func approvedButNotSent() async throws {
        let mac = try await mac()
        async let reply = ask(mac)
        try await shown(mac)
        mac.store.down.withLock { $0 = true }
        mac.approvals.approve()
        while true {
            if case .unsent = mac.approvals.stage { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        mac.approvals.dismiss()
        #expect(await reply == .failed(LookProblem.unsure.description))
        #expect(mac.approvals.stage == nil)
    }

    @Test func aCancelledTouchIDCanBeTriedAgain() async throws {
        let mac = try await mac()
        presence.present = false
        try await running(mac.store) {
            async let reply = ask(mac)
            let review = try await shown(mac)
            mac.approvals.approve()
            while mac.approvals.stage != .asking(review, problem: "Not approved.") { try await Task.sleep(for: .milliseconds(5)) }
            #expect(mac.store.requests.isEmpty)
            presence.present = true
            mac.approvals.approve()
            #expect(await reply == Self.done)
        }
    }

    @Test func removingTheServerEndsIt() async throws {
        let mac = try await mac()
        async let reply = ask(mac)
        try await shown(mac)
        mac.does.close()
        mac.approvals.close()
        #expect(await reply == .unanswered)
        #expect(await ask(mac) == .failed(LookProblem.away.description))
        #expect(mac.store.requests.isEmpty)
    }
}
