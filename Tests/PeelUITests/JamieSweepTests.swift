import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The sweep that keeps each Jamie knowing who is speaking (`JamieSweep`,
/// what `AppModel.markLinkedJamies` runs as the account opens and on each
/// connection), on a real engine and a stand-in tribes server.
/// Each test a minute at most: one that stops answering fails by its name
/// rather than holding up the whole run.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct JamieSweepTests {
    let profile = TempProfile()

    /// On the Mac the account opens before the engine connects: that sweep
    /// does nothing and asks nobody which tribes have Jamie. The connection
    /// then marks Jamie.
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
        // Shut down whatever the expectations say: mqtt-nio requires it before its client is freed.
        await engine.disconnect()
        #expect(marked?.members[club]?.member(jamie)?.seesSenders == true)
        #expect(server.commands == ["ListMembers", "ShowSenders on"])
    }

    /// The Jamies a sweep marks: each box's in each tribe the person added
    /// there. A box with no Sphinx host ready has no Jamie to mark.
    @Test func theSweepMarksEachBoxsJamie() {
        let boxes = [BoxPlaces(jamie: "box-jamie", tribes: ["tribe-c", "tribe-b"]),
                     BoxPlaces(jamie: nil, tribes: ["tribe-d"])]
        let said = { (jamies: [(member: String, tribe: String)]) in jamies.map { "\($0.member) \($0.tribe)" } }
        #expect(said(JamieSweep.jamies(boxes: boxes)) == ["box-jamie tribe-b", "box-jamie tribe-c"])
    }
}
