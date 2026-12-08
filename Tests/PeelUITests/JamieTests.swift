import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The sweep that keeps each Jamie knowing who is speaking (`JamieSweep`,
/// what `AppModel.markLinkedJamies` runs on each connection), on a real
/// engine and a stand-in tribes server.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct JamieSweepTests {
    let profile = TempProfile()

    @Test func theSweepWaitsForTheConnection() async throws {
        let (club, jamie) = (strangerKey, key3G)
        let server = TribesServer(tribe: club, jamie: jamie, listed: [.confirmed])
        let engine = try testEngine(try ownedTribeStorage(profile, tribe: club))
        server.engine = engine
        await engine.useTransportForTesting(server.transport)
        let sweep = JamieSweep()
        var asked = 0
        func run(connected: Bool) async -> Engine.SendersSweep? {
            await sweep.run(on: engine, connected: connected, jamies: {
                asked += 1
                return [(jamie, club)]
            })
        }
        #expect(await run(connected: false) == nil)
        #expect(asked == 0 && server.commands.isEmpty)
        let marked = await run(connected: true)
        await engine.disconnect()
        #expect(marked?.members[club]?.member(jamie)?.seesSenders == true)
        #expect(server.commands == ["ListMembers", "ShowSenders on"])
    }

    @Test func theSweepMarksEachBoxsJamie() {
        let boxes = [BoxPlaces(jamie: "box-jamie", tribes: ["tribe-c", "tribe-b"]),
                     BoxPlaces(jamie: nil, tribes: ["tribe-d"])]
        let said = { (jamies: [(member: String, tribe: String)]) in jamies.map { "\($0.member) \($0.tribe)" } }
        #expect(said(JamieSweep.jamies(boxes: boxes)) == ["box-jamie tribe-b", "box-jamie tribe-c"])
    }
}

/// A Jamie the person took out of a tribe is on its way out for a minute
/// (`JamieApprovals.isLeaving`): its box tells it to go, or the tribes
/// server drops it, a moment after. Until then it is still on the tribe's
/// list, and is neither said as another Jamie there nor removed again (a
/// second removal would count a member out twice).
struct JamieLeavingTests {
    private let club = strangerKey
    private let jamie = key3G
    private let removed = Date(timeIntervalSince1970: 1_000)

    @Test func aJamieJustTakenOutIsLeavingForAMinute() {
        var approvals = JamieApprovals()
        #expect(!approvals.isLeaving(jamie, in: club, now: removed))
        approvals.leaving[JamieApprovals.key(club.uppercased(), jamie.uppercased())] = removed
        #expect(approvals.isLeaving(jamie, in: club, now: removed))
        #expect(approvals.isLeaving(jamie, in: club, now: removed.addingTimeInterval(59)))
    }

    /// Past its minute it did not leave; and taking one out says nothing of
    /// another tribe, another Jamie, or a time before it.
    @Test(arguments: [
        (tribe: strangerKey, jamie: key3G, after: 60.0),
        (tribe: strangerKey, jamie: key3G, after: 6 * 3600.0),
        (tribe: key2G, jamie: key3G, after: 1.0),
        (tribe: strangerKey, jamie: keyG, after: 1.0),
        (tribe: strangerKey, jamie: key3G, after: -1.0),
    ])
    func onlyThatJamieInThatTribeWithinTheMinuteIsLeaving(tribe: String, jamie: String, after: TimeInterval) {
        var approvals = JamieApprovals()
        approvals.leaving[JamieApprovals.key(club, self.jamie)] = removed
        #expect(!approvals.isLeaving(jamie, in: tribe, now: removed.addingTimeInterval(after)))
    }
}

/// What a tribe's Jamie row says above the other Jamies it lists, and
/// how it lists each (`TribeJamiePicker.othersNote`, `line(of:)`;
/// docs/jamie-tribes.md, "One Jamie"). One the owner's Peel marked is said
/// as a Jamie. One that only shares Jamie's name may be a person: never
/// called a Jamie, and never said to be the one to remove. Each is listed
/// by its own name and key, since that line is what its Remove takes out.
@MainActor
struct JamieRowTests {
    private let lab = JamieSource.box("https://lab.example/")

    private func member(_ alias: String, marked: Bool = false, key: String = key3G) -> TribeMember {
        TribeMember(alias: alias, photoURL: nil, pubkey: key, pending: false, seesSenders: marked)
    }

    @Test func aMarkedOneIsSaidAsAJamie() throws {
        #expect(TribeJamiePicker.othersNote([], pick: lab) == nil)
        let beside = try #require(TribeJamiePicker.othersNote([member("Jamie", marked: true)], pick: lab))
        #expect(beside.contains("Another Jamie"))
        // With no Jamie of the person's: only where it is not from, which may be their other device's server.
        let alone = try #require(TribeJamiePicker.othersNote([member("Jamie", marked: true)], pick: .noJamie))
        #expect(alone.contains("not linked here") && !alone.contains("Another"))
        // A marked one among them: its words win.
        #expect(TribeJamiePicker.othersNote([member("Jamie_2"), member("Jamie", marked: true)], pick: lab) == beside)
    }

    /// The name is the one the two share, without the `_2` and as one
    /// line: a member picks their alias, and the owner reads this line.
    @Test(arguments: [("Jamie", "Jamie"), ("Jamie_2", "Jamie"), ("Ja\nmie\u{202E}", "Ja mie")])
    func oneThatOnlySharesJamiesNameIsNeverCalledAJamie(alias: String, shown: String) throws {
        let note = try #require(TribeJamiePicker.othersNote([member(alias)], pick: lab))
        #expect(note.contains("share the name \(shown),") && note.contains("\(shown)_2"))
        #expect(!note.contains("Another Jamie") && !note.contains("old") && !note.contains("\n") && !note.contains("\u{202E}"))
    }

    /// Each other Jamie's line names that member as the tribe lists it
    /// (the `_2` kept: it is what Members shows) with the ends of its key,
    /// so two of one name are told apart, on one line whatever the alias holds.
    @Test func eachOtherJamieIsListedByItsOwnNameAndKey() {
        let first = String(repeating: "02", count: 33), second = "03" + String(repeating: "ab", count: 32)
        #expect(TribeJamiePicker.line(of: member("Jamie_2", key: first)) == "Jamie_2 · 020202…0202")
        #expect(TribeJamiePicker.line(of: member("Jamie_2", key: second)) == "Jamie_2 · 03abab…abab")
        #expect(TribeJamiePicker.line(of: member("Ja\nmie", key: first)) == "Ja mie · 020202…0202")
        // The list of people seen posting names no keys: the name alone.
        #expect(TribeJamiePicker.line(of: TribeMember(alias: "Kate", photoURL: nil, pubkey: nil, pending: false)) == "Kate")
    }
}
