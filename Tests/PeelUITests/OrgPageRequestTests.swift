import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// `OrgPageRequest` and `JamieSweep` tests.
@MainActor
struct OrgPageRequestTests {
    @Test(arguments: [
        ("https://acme.sphinx.chat/lab/?app=x&solo=1", "https://acme.sphinx.chat", "/lab/"),
        ("https://ACME.sphinx.chat:443/lab/?app=x&solo=1", "https://acme.sphinx.chat", "/lab/"),
        ("http://127.0.0.1:3417/?app=x&solo=1", "http://127.0.0.1:3417", "/"),
    ])
    func aPageKeepsToItsStrutsFolder(page: String, origin: String, folder: String) {
        let request = OrgPageRequest(url: URL(string: page)!, token: "t\"</script>", peer: "acme", workspace: "Acme")
        #expect(request.origin == origin && request.folder == folder)
        #expect(request.serves(URL(string: origin + folder + "jobs/j/files/a.md?t=1")!))
        #expect(!request.serves(URL(string: "https://evil.example" + folder)!))
        if folder != "/" { #expect(!request.serves(URL(string: origin + "/other/")!)) }
        #expect(request.request.value(forHTTPHeaderField: "Authorization") == "Bearer t\"</script>")
        #expect(request.request.url == request.url && !request.url.absoluteString.contains("script"))
        // The token rides as a JSON literal, checked against the origin and the folder before it is set.
        #expect(request.handOver.contains(#"["\#(origin)","\#(folder)","t\"</script>"]"#))
        #expect(request.handOver.contains("location.origin === origin && location.pathname.startsWith(folder)"))
    }

    /// On the iPhone a page's link to another app opens that app alone on
    /// the server's strut, at the view it names, with the token; a page loaded
    /// again goes where it moved to, with the token, while that is strut's UI.
    @Test func aLinkToAnotherAppOpensItAloneOnTheServersStrutWithTheToken() throws {
        let request = OrgPageRequest(url: URL(string: "https://acme.sphinx.chat/lab/?app=x&solo=1")!, token: "t", peer: "acme", workspace: "Acme")
        let board = URL(string: "https://acme.sphinx.chat/lab/?app=board&input=v%3D1")!
        let link = try #require(request.appLink(board, from: request.url))
        let there = try #require(request.request(for: link))
        #expect(there.url?.absoluteString == "https://acme.sphinx.chat/lab/?app=board&input=v%3D1&solo=1")
        #expect(there.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        // From a file (words a model wrote), none.
        #expect(request.appLink(board, from: URL(string: "https://acme.sphinx.chat/lab/?artifact=%2Fjobs%2Fj%2Ffiles%2Fr.md&solo=1")!) == nil)
        // Another service on the host, no app, or another peer's app: no link.
        #expect(request.appLink(URL(string: "https://acme.sphinx.chat/other/?app=board")!, from: request.url) == nil)
        #expect(request.appLink(URL(string: "https://acme.sphinx.chat/lab/?wf=clip&run=1")!, from: request.url) == nil)
        #expect(request.appLink(URL(string: "https://acme.sphinx.chat/lab/?app=%40globex%2Fx")!, from: request.url) == nil)
        let moved = URL(string: "https://acme.sphinx.chat/lab/?app=x&input=v%3D2&solo=1")!
        #expect(request.request(at: moved)?.url == moved)
        #expect(request.request(at: moved)?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        // A file opened in place, or anywhere else: not this.
        #expect(request.request(at: URL(string: "https://acme.sphinx.chat/lab/jobs/j/files/a.pdf?t=1")!) == nil)
        #expect(request.request(at: URL(string: "https://evil.example/lab/?app=x")!) == nil)
    }
}

/// The sweep that keeps each Jamie knowing who is speaking (`JamieSweep`,
/// what `AppModel.markLinkedJamies` runs as the account opens and on each
/// connection), on a real engine and a stand-in tribes server.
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

struct JamieLeavingTests {
    private let club = strangerKey
    private let jamie = key3G
    private let removed = Date(timeIntervalSince1970: 1_000)

    private func member(pending: Bool = false) -> TribeMember {
        TribeMember(alias: "Jamie", photoURL: nil, pubkey: jamie, pending: pending)
    }

    @Test func aJamieJustTakenOutIsNotSomeoneElses() {
        var approvals = JamieApprovals()
        #expect(approvals.isOthers(member(), jamie: jamie, in: club, now: removed))
        approvals.leaving[JamieApprovals.key(club.uppercased(), jamie.uppercased())] = removed
        #expect(!approvals.isOthers(member(), jamie: jamie, in: club, now: removed))
        #expect(!approvals.isOthers(member(), jamie: jamie, in: club, now: removed.addingTimeInterval(59)))
    }

    @Test(arguments: [
        (pending: true, tribe: strangerKey, after: 1.0),
        (pending: false, tribe: strangerKey, after: 60.0),
        (pending: false, tribe: strangerKey, after: 6 * 3600.0),
        (pending: false, tribe: key2G, after: 1.0),
        (pending: false, tribe: strangerKey, after: -1.0),
    ])
    func takingJamieOutHidesNoOtherJamie(pending: Bool, tribe: String, after: TimeInterval) {
        var approvals = JamieApprovals()
        approvals.leaving[JamieApprovals.key(club, jamie)] = removed
        #expect(approvals.isOthers(member(pending: pending), jamie: jamie, in: tribe, now: removed.addingTimeInterval(after)))
    }
}
