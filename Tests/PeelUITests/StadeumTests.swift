import Foundation
import Synchronization
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The Stadeum pairing the Mac and the iPhone share (`Stadeum`): kept with
/// the account, paired against a stand-in Hive, revoked, let go with the
/// account, the apps it lists, and how something opens on an org's own
/// strut for the iPhone.
/// Each test a minute at most: one that stops answering fails by its name
/// rather than holding up the whole run.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct StadeumTests {
    /// A peer record as Hive gives one.
    nonisolated static func peer(_ id: String, _ label: String) -> String {
        #"{"id":"\#(id)","baseUrl":"https://\#(id).sphinx.chat:3355/lab","token":"jwt-\#(id)","label":"\#(label)"}"#
    }

    /// A development profile in a folder of its own.
    private func profile() throws -> Profile {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stadeum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return Profile(developmentAt: folder)
    }

    private func link(hive: URL, peers: [String], renewedAt: Date = Date()) throws -> HiveLink {
        let peers = try JSONDecoder().decode([StadeumPeer].self, from: Data("[\(peers.joined(separator: ","))]".utf8))
        return HiveLink(hive: hive, credential: "hivedev_abc", deviceID: "dev-1", deviceName: "iPhone", actor: "tom-cm1",
                        peers: peers, errors: [], expiresAt: nil, renewedAt: renewedAt)
    }

    /// Waits for `done`, a few seconds at most.
    private func until(_ done: () -> Bool) async {
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @MainActor final class Recorder: StadeumHost {
        var calls: [String] = []
        func stadeum(willKeep link: HiveLink, replacing kept: HiveLink?) throws { calls.append("willKeep \(link.actor)") }
        func stadeum(kept link: HiveLink, changed: Bool) { calls.append("kept changed=\(changed)") }
        func stadeumRevoked() { calls.append("revoked") }
        func stadeumDisconnected(actor: String?) throws { calls.append("disconnected \(actor ?? "nil")") }
    }

    /// A development profile whose pairing is `item`, holding a link recorded for `pubkey`.
    private func profile(keeping pubkey: String?, in item: MemoryItem) throws -> Profile {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stadeum-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var kept = try link(hive: URL(string: "http://127.0.0.1:1")!, peers: [])
        kept.identified = true
        kept.sphinxPubkey = pubkey
        try kept.write(to: item)
        return Profile(developmentAt: folder, hive: item)
    }

    @Test func aRestoredAccountKeepsItsOwnPairing() async throws {
        let item = MemoryItem()
        let stadeum = Stadeum()
        stadeum.sphinxProof = { SphinxProof(pubkey: "02aa", token: "t") }
        stadeum.open(try profile(keeping: "02aa", in: item), renewNow: false)
        stadeum.accountRestored()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(stadeum.status == .connected && stadeum.link != nil && item.value != nil && !stadeum.reconnectHint)
        stadeum.close()
    }

    @Test func aRestoredAccountLetsGoAnotherAccountsPairing() async throws {
        let item = MemoryItem()
        let stadeum = Stadeum()
        stadeum.sphinxProof = { SphinxProof(pubkey: "02bb", token: "t") }
        stadeum.open(try profile(keeping: "02aa", in: item), renewNow: false)
        stadeum.accountRestored()
        await until { stadeum.link == nil }
        #expect(stadeum.status == .off && stadeum.link == nil && item.value == nil && stadeum.reconnectHint)
        stadeum.connect(as: "iPhone")
        #expect(!stadeum.reconnectHint)
        stadeum.close()
    }

    @Test func aPairingWithNoRecordedAccountIsKept() async throws {
        let item = MemoryItem()
        let stadeum = Stadeum()
        stadeum.open(try profile(keeping: nil, in: item), renewNow: false)
        stadeum.accountRestored()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(stadeum.status == .connected && item.value != nil && !stadeum.reconnectHint)
        stadeum.close()
    }

    @Test func aRestoreWithNoPairingSaysToConnectAgain() throws {
        let stadeum = Stadeum()
        stadeum.accountRestored()
        stadeum.open(try profile(), renewNow: false)
        #expect(stadeum.status == .off && stadeum.reconnectHint)
        stadeum.dismissReconnectHint()
        #expect(!stadeum.reconnectHint)
        stadeum.close()
    }

    @Test func disconnectingDeletesThePairing() throws {
        let item = MemoryItem()
        let stadeum = Stadeum()
        stadeum.open(try profile(keeping: "02aa", in: item), renewNow: false)
        stadeum.disconnect()
        #expect(item.value == nil && stadeum.link == nil && stadeum.status == .off)
        stadeum.close()
    }

    @Test func aPairingIsKeptWithTheAccountAndTheHostIsTold() async throws {
        let hive = try await hive(interval: 1) {
            (200, #"{"credential":"hivedev_abc","device":{"id":"dev-1"},"actor":"tom-cm1","peers":[\#(Self.peer("acme", "Acme"))]}"#)
        }
        defer { hive.stop() }
        let profile = try profile()
        let host = Recorder()
        let stadeum = Stadeum()
        stadeum.client = { _ in HiveClient(hive: URL(string: "http://127.0.0.1:\(hive.port)")!) }
        stadeum.host = host
        stadeum.open(profile)
        #expect(stadeum.status == .off)
        stadeum.connect(as: "iPhone")
        await until { stadeum.status == .connected }
        #expect(stadeum.status == .connected && stadeum.live.map(\.id) == ["acme"])
        #expect(host.calls == ["willKeep tom-cm1", "kept changed=true"])
        // Kept with the account: opened again, it is there.
        let again = Stadeum()
        again.open(profile)
        #expect(again.link?.credential == "hivedev_abc" && again.status == .connected)
        again.close()
        stadeum.close()
    }

    /// A stand-in Hive whose code lasts `expiresIn` and is polled every
    /// `interval`, answering each poll with `token`, and anything else with
    /// `other`'s answer (a 404 when it has none).
    private func hive(
        interval: Int, expiresIn: Int = 600, token: @escaping @Sendable () -> (Int, String),
        other: @escaping @Sendable (String) -> (Int, String)? = { _ in nil }
    ) async throws -> HTTPStub {
        try await HTTPStub { port, request in
            if request.hasPrefix("POST /api/strut-devices/pair/token") { return token() }
            if request.hasPrefix("POST /api/strut-devices/pair") {
                return (200, #"{"deviceCode":"dc","userCode":"BCDF-GHJK","verificationUri":"http://127.0.0.1:\#(port)/pair","verificationUriComplete":"http://127.0.0.1:\#(port)/pair?code=BCDF-GHJK","expiresIn":\#(expiresIn),"interval":\#(interval)}"#)
            }
            return other(request) ?? (404, "{}")
        }
    }

    /// This account's Sphinx key and its proof, as its engine would sign them.
    nonisolated static let proof = SphinxProof(pubkey: String(repeating: "02", count: 33), token: "dG9rZW4")

    /// Paired, the device tells Stadeum the person's Sphinx account
    /// (`POST /api/strut-devices/sphinx`), with the device credential,
    /// never in the pairing's way; linked, it is identified, kept with the link.
    @Test func aPairingTellsStadeumTheSphinxAccount() async throws {
        let hive = try await hive(interval: 1) {
            (200, #"{"credential":"hivedev_abc","device":{"id":"dev-1"},"actor":"tom-cm1","peers":[\#(Self.peer("acme", "Acme"))]}"#)
        } other: { request in
            request.hasPrefix("POST /api/strut-devices/sphinx ") ? (200, #"{"linked":true}"#) : nil
        }
        defer { hive.stop() }
        let profile = try profile()
        let stadeum = Stadeum()
        stadeum.client = { _ in HiveClient(hive: URL(string: "http://127.0.0.1:\(hive.port)")!) }
        stadeum.sphinxProof = { Self.proof }
        stadeum.open(profile)
        stadeum.connect(as: "Mac")
        await until { stadeum.identified }
        #expect(stadeum.status == .connected && stadeum.identified)
        let told = try #require(hive.requests.first { $0.hasPrefix("POST /api/strut-devices/sphinx ") })
        #expect(told.contains("Authorization: Bearer hivedev_abc") && told.hasSuffix(#"{"pubkey":"\#(Self.proof.pubkey)","token":"dG9rZW4"}"#))
        stadeum.close()
        let again = Stadeum()
        again.open(profile, renewNow: false)
        #expect(again.identified)
        again.close()
    }

    /// While Stadeum does not know the person's Sphinx account, the device
    /// tells it once a launch (the iPhone opens it at every unlock) and
    /// after each renewal that says so: a Stadeum without the route is asked
    /// again at the next renewal, a refusal is said once and that key never
    /// asked about again on this pairing, and none goes out once a renewal
    /// says Stadeum knows it.
    @Test func theSphinxAccountIsToldAtLaunchAndAfterARenewalWhileStadeumDoesNotKnowIt() async throws {
        let told = Mutex(0)
        let answer = Mutex((404, #"{"error":"Not found"}"#))
        let knows = Mutex(false)
        let hive = try await HTTPStub { _, request in
            if request.hasPrefix("POST /api/strut-devices/sphinx ") {
                told.withLock { $0 += 1 }
                return answer.withLock { $0 }
            }
            if request.hasPrefix("GET /api/strut-devices/peers ") {
                return (200, #"{"actor":"tom-cm1","peers":[\#(Self.peer("acme", "Acme"))],"errors":[],"sphinx":\#(knows.withLock { $0 })}"#)
            }
            return (404, "{}")
        }
        defer { hive.stop() }
        let profile = try profile()
        let hiveURL = URL(string: "http://127.0.0.1:\(hive.port)")!
        var kept = try link(hive: hiveURL, peers: [Self.peer("acme", "Acme")])
        kept.identified = false
        try kept.write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.sphinxProof = { Self.proof }
        // A launch, the link not due: Stadeum asked once, and it has no route yet.
        stadeum.open(profile, renewNow: false)
        await until { told.withLock { $0 } == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(told.withLock { $0 } == 1 && !stadeum.identified && stadeum.problem == nil)
        // Opened again in the same run of Peel (an unlock): not asked again.
        stadeum.open(profile, renewNow: false)
        try await Task.sleep(for: .milliseconds(200))
        #expect(told.withLock { $0 } == 1)

        /// The kept link, due for renewal.
        func due() throws {
            let stored = try HiveLink.read(from: profile.hive)
            var link = try #require(stored)
            link.renewedAt = Date(timeIntervalSinceNow: -2 * 24 * 3600)
            try link.write(to: profile.hive)
        }
        // A renewal saying Stadeum does not know it: asked again; refused, said once.
        answer.withLock { $0 = (409, #"{"error":"This Sphinx account is linked to another Hive user."}"#) }
        try due()
        stadeum.open(profile, renewNow: false)
        await until { stadeum.problem != nil }
        #expect(told.withLock { $0 } == 2 && stadeum.problem == "This Sphinx account is linked to another Hive user.")
        #expect(try HiveLink.read(from: profile.hive)?.sphinxRefused?.pubkey == Self.proof.pubkey)
        // The next renewal says the same: that key is not asked about again, and the refusal is not said again.
        try due()
        stadeum.open(profile, renewNow: false)
        await until { stadeum.link?.renewedAt ?? .distantPast > Date(timeIntervalSinceNow: -60) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(told.withLock { $0 } == 2 && stadeum.problem == nil)
        // Nor at the next launch.
        let next = Stadeum()
        next.sphinxProof = { Self.proof }
        next.open(profile, renewNow: false)
        try await Task.sleep(for: .milliseconds(200))
        #expect(told.withLock { $0 } == 2)
        next.close()

        // Another key (another account) is asked about; a renewal saying Stadeum knows the person asks nothing.
        let other = Stadeum()
        other.sphinxProof = { SphinxProof(pubkey: String(repeating: "03", count: 33), token: "dG9rZW4") }
        knows.withLock { $0 = true }
        answer.withLock { $0 = (200, #"{"linked":true}"#) }
        try due()
        other.open(profile, renewNow: false)
        await until { other.identified }
        #expect(told.withLock { $0 } == 3 && other.identified)
        try due()
        let after = told.withLock { $0 }
        // The pairing now belongs to that key, so a renewal that says Stadeum knows it asks nothing.
        stadeum.sphinxProof = other.sphinxProof
        stadeum.open(profile, renewNow: false)
        await until { stadeum.link?.renewedAt ?? .distantPast > Date(timeIntervalSinceNow: -60) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(told.withLock { $0 } == after && stadeum.identified)
        other.close()
        stadeum.close()
    }

    /// Back in front (from Safari, where the person approved it), a pairing
    /// polls Hive at once rather than at its next interval.
    @Test func comingBackToTheFrontPollsHiveAtOnce() async throws {
        let hive = try await hive(interval: 600) {
            (200, #"{"credential":"hivedev_abc","device":{"id":"dev-1"},"actor":"tom-cm1","peers":[\#(Self.peer("acme", "Acme"))]}"#)
        }
        defer { hive.stop() }
        let stadeum = Stadeum()
        stadeum.client = { _ in HiveClient(hive: URL(string: "http://127.0.0.1:\(hive.port)")!) }
        stadeum.open(try profile())
        stadeum.connect(as: "iPhone")
        await until { if case .pairing = stadeum.status { true } else { false } }
        stadeum.cameToFront()
        await until { stadeum.status == .connected }
        #expect(stadeum.live.map(\.id) == ["acme"] && hive.requests.count == 2)
        stadeum.close()
    }

    /// A code Hive no longer has is said for what it is: run out (approved
    /// or not, Peel was not back in time to collect it), or gone sooner.
    @Test(arguments: [
        // Polled after its one second: run out.
        (1, false, "The code ran out before pairing finished. Connect again, then approve it in Hive and come back to Peel within 1 minute."),
        // Polled at once, back in front, with ten minutes left: gone sooner.
        (600, true, "Hive no longer has this code, so pairing didn't finish. Connect again."),
    ])
    func aCodeHiveNoLongerHasIsSaidForWhatItIs(expiresIn: Int, front: Bool, said: String) async throws {
        let hive = try await hive(interval: 1, expiresIn: expiresIn) { (400, #"{"error":"expired_token"}"#) }
        defer { hive.stop() }
        let stadeum = Stadeum()
        stadeum.client = { _ in HiveClient(hive: URL(string: "http://127.0.0.1:\(hive.port)")!) }
        stadeum.open(try profile())
        stadeum.connect(as: "iPhone")
        await until { if case .pairing = stadeum.status { true } else { false } }
        if front { stadeum.cameToFront() }
        await until { stadeum.problem != nil }
        #expect(stadeum.status == .off && stadeum.problem == said)
        stadeum.close()
    }

    @Test func aRevokedDeviceKeepsItsOrgsListedButUsesNone() async throws {
        let asked = Mutex(0)
        let hive = try await HTTPStub { _, _ in
            asked.withLock { $0 += 1 }
            return (401, #"{"error":"Unauthorized"}"#)
        }
        defer { hive.stop() }
        let profile = try profile()
        // Due: a day since it was last renewed.
        try link(hive: URL(string: "http://127.0.0.1:\(hive.port)")!, peers: [Self.peer("acme", "Acme")],
                 renewedAt: Date(timeIntervalSinceNow: -2 * 24 * 3600)).write(to: profile.hive)
        let host = Recorder()
        let stadeum = Stadeum()
        stadeum.host = host
        stadeum.open(profile)
        await until { stadeum.revoked }
        #expect(stadeum.status == .needsPairing && stadeum.live.isEmpty && stadeum.link?.peers.count == 1)
        #expect(host.calls == ["revoked"])
        let file = try #require(AgentArtifact.Handle(path: "/peers/acme/jobs/j-1/files/plan.md"))
        #expect(stadeum.opening(file) == .connectFirst)
        // Kept with the link: opened again (an unlock, a restart), still revoked, and Hive not asked again.
        stadeum.close()
        let again = Stadeum()
        again.open(profile)
        #expect(again.revoked && again.status == .needsPairing && again.live.isEmpty)
        again.renewIfDue()
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked.withLock { $0 } == 1)
        again.close()
    }

    @Test func closingTheAccountLetsGoOfEverythingButThePersonsOwnApps() async throws {
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile)
        stadeum.apps = [WorkspaceApp(peer: nil, name: "mine", title: "Mine", about: nil),
                        WorkspaceApp(peer: "acme", name: "board", title: "Board", about: nil)]
        stadeum.close()
        #expect(stadeum.status == .off && stadeum.link == nil && stadeum.live.isEmpty)
        #expect(stadeum.apps.map(\.name) == ["mine"])
    }

    @Test func somethingOpensOnItsOrgsOwnStrutOrSaysWhyNot() async throws {
        let profile = try profile()
        let stadeum = Stadeum()
        let file = try #require(AgentArtifact.Handle(path: "/peers/acme/jobs/peer%2Fj-1/files/plan.md"))
        #expect(stadeum.opening(file) == .connectFirst)
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        stadeum.open(profile)
        guard case .page(let page) = stadeum.opening(file) else {
            Issue.record("no page")
            return
        }
        #expect(page.url.absoluteString == "https://acme.sphinx.chat:3355/lab/?artifact=%2Fjobs%2Fpeer%252Fj-1%2Ffiles%2Fplan.md&solo=1")
        #expect(page.token == "jwt-acme" && page.peer == "acme" && page.workspace == "Acme")
        // Never described with its token.
        #expect(!"\(page)".contains("jwt") && !String(reflecting: page).contains("jwt") && !"\(Mirror(reflecting: page).children.map(\.value))".contains("jwt"))
        let app = WorkspaceApp(peer: "acme", name: "hive/board", title: "Board", about: nil)
        guard case .page(let appPage) = stadeum.opening(app) else {
            Issue.record("no app page")
            return
        }
        #expect(appPage.url.absoluteString == "https://acme.sphinx.chat:3355/lab/?app=hive%2Fboard&solo=1")
        // Titled by the app's own, or the artifact's the caller names; the token still hidden.
        #expect(appPage.title == "Board" && page.title == nil)
        guard case .page(let titled) = stadeum.opening(file, title: "Plan") else {
            Issue.record("no titled page")
            return
        }
        #expect(titled.title == "Plan" && titled.workspace == "Acme")
        #expect(!"\(titled)".contains("jwt") && !"\(titled)".contains("Plan") && !String(reflecting: titled).contains("jwt"))
        let handle1 = try #require(AgentArtifact.Handle(path: "/peers/globex/jobs/j/files/a.md"))
        #expect(stadeum.opening(handle1) == .notPaired("globex"))
        let handle2 = try #require(AgentArtifact.Handle(path: "/jobs/j/files/a.md"))
        #expect(stadeum.opening(handle2) == .onMac)
        #expect(stadeum.opening(WorkspaceApp(peer: nil, name: "mine", title: "Mine", about: nil)) == .onMac)
        stadeum.close()
    }

    @Test func aTappedHiveLinkOpensAPairedWorkspacesAppOrSaysToConnectFirst() throws {
        let profile = try profile()
        let stadeum = Stadeum()
        let mine = URL(string: "https://hive.sphinx.chat/w/acme/apps/hive/board")!
        // No Stadeum here yet.
        #expect(stadeum.tap(mine) == .connectFirst("acme"))
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        stadeum.open(profile)
        guard case .open(let page, let request) = stadeum.tap(mine) else {
            Issue.record("a paired workspace's app did not open")
            return
        }
        #expect(page == OrgPage.app("hive/board", on: "acme") && request.peer == "acme")
        // A workspace not paired here, then links that are not Hive's apps.
        #expect(stadeum.tap(URL(string: "https://hive.sphinx.chat/w/globex/apps/board")!) == .connectFirst("globex"))
        #expect(stadeum.tap(URL(string: "https://example.com/w/acme/apps/board")!) == .notOurs)
        #expect(stadeum.tap(URL(string: "http://hive.sphinx.chat/w/acme/apps/board")!) == .notOurs)
        #expect(stadeum.tap(URL(string: "https://hive.sphinx.chat/w/acme")!) == .notOurs)
        stadeum.close()
    }

    /// A tribe's Jamie as Hive keeps it (docs/hive-tribes.md): unknown
    /// until read, read again at most once a minute for an approval,
    /// offered with the org it is linked to even when this device no longer
    /// pairs that org (the row says what is true), linked and unlinked
    /// through Hive, and let go with the account. A deliverable sent in a
    /// tribe opens only on an org this device pairs.
    @Test func aTribesJamieIsHivesAndItsDeliverablesOpenOnlyOnAPairedOrg() async throws {
        let tribe = String(repeating: "ab", count: 33), jamie = String(repeating: "0c", count: 33)
        let reads = Mutex(0)
        let hive = try await HTTPStub { _, request in
            let line = request.prefix { $0 != "\r" }
            if line.hasPrefix("GET /api/strut-devices/tribes ") {
                reads.withLock { $0 += 1 }
                return (200, #"{"jamie":{"pubkey":"\#(jamie)","alias":"Jamie"},"tribes":[{"pubkey":"\#(tribe)","host":"h","workspace":"initech"}]}"#)
            }
            if line.hasPrefix("POST /api/strut-devices/tribes ") {
                return (200, #"{"jamie":{"pubkey":"\#(jamie)","alias":"Jamie"},"tribe":{"pubkey":"\#(tribe)","host":"h","workspace":"acme"}}"#)
            }
            if line.hasPrefix("DELETE /api/strut-devices/tribes/\(tribe) ") { return (200, #"{"unlinked":true}"#) }
            return (404, "{}")
        }
        defer { hive.stop() }
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:\(hive.port)")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile, renewNow: false)
        #expect(stadeum.jamiePick(of: tribe) == nil)

        await stadeum.readJamieLinks()
        #expect(stadeum.jamiePick(of: tribe.uppercased()) == "initech")
        #expect(JamieChoices(orgs: stadeum.jamieOrgs).options(for: tribe).map(\.name) == ["Acme", "@initech", "No Jamie"])
        await stadeum.readJamieLinks(ifOlderThan: 60)
        #expect(reads.withLock { $0 } == 1)

        let record = Tribe(pubkey: tribe, host: "tribes.v2.sphinx.chat", isPrivate: true, isOwner: true)
        try await stadeum.setJamie(stadeum.live.first, for: record)
        #expect(stadeum.jamiePick(of: tribe) == "acme" && stadeum.jamieLinks?.jamie.pubkey == jamie)
        try await stadeum.setJamie(nil, for: record)
        #expect(stadeum.jamiePick(of: tribe) == "" && JamieChoices(orgs: stadeum.jamieOrgs).options(for: tribe).map(\.id) == ["acme", ""])

        let handle3 = try #require(AgentArtifact.Handle(app: "@acme/board"))
        #expect(stadeum.opensFromTribe(handle3))
        let handle4 = try #require(AgentArtifact.Handle(path: "/peers/initech/jobs/j/files/a.md"))
        #expect(!stadeum.opensFromTribe(handle4))
        let handle5 = try #require(AgentArtifact.Handle(path: "/jobs/j/files/a.md"))
        #expect(!stadeum.opensFromTribe(handle5))
        stadeum.close()
        #expect(stadeum.jamieLinks == nil && stadeum.jamiePick(of: tribe) == nil && stadeum.jamieOrgs == nil)
    }

    /// An unlink Hive refuses changes nothing: the tribe stays linked, so
    /// Jamie keeps its mark (`AppModel.setJamie` unmarks only on Hive's
    /// yes). One Hive takes answers Jamie's key, the member to unmark; a
    /// tribe that was not linked here answers none.
    @Test func anUnlinkHiveRefusesKeepsTheLinkAndOnlyATakenOneNamesJamie() async throws {
        let tribe = String(repeating: "ab", count: 33), other = String(repeating: "cd", count: 33)
        let jamie = String(repeating: "0c", count: 33)
        let refusing = Mutex(true)
        let hive = try await HTTPStub { _, request in
            if request.hasPrefix("GET /api/strut-devices/tribes ") {
                return (200, #"{"jamie":{"pubkey":"\#(jamie)","alias":"Jamie"},"tribes":[{"pubkey":"\#(tribe)","host":"h","workspace":"acme"}]}"#)
            }
            if request.hasPrefix("DELETE /api/strut-devices/tribes/") {
                return refusing.withLock { $0 } ? (500, #"{"error":"Failed to unlink"}"#) : (200, #"{"unlinked":true}"#)
            }
            return (404, "{}")
        }
        defer { hive.stop() }
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:\(hive.port)")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile, renewNow: false)
        await stadeum.readJamieLinks()
        let record = Tribe(pubkey: tribe, host: "h", isOwner: true)

        await #expect(throws: PeelError.self) { try await stadeum.setJamie(nil, for: record) }
        #expect(stadeum.jamiePick(of: tribe) == "acme")
        refusing.withLock { $0 = false }
        #expect(try await stadeum.setJamie(nil, for: record) == jamie)
        #expect(stadeum.jamiePick(of: tribe) == "")
        #expect(try await stadeum.setJamie(nil, for: Tribe(pubkey: other, host: "h", isOwner: true)) == nil)
        stadeum.close()
    }

    /// A read of the links that Hive answers after this device linked the
    /// tribe does not take the link back, and the next read asks again.
    @Test func aReadAnsweredAfterALinkDoesNotTakeItBack() async throws {
        let tribe = String(repeating: "ab", count: 33), jamie = String(repeating: "0c", count: 33)
        let asked = DispatchSemaphore(value: 0), answer = DispatchSemaphore(value: 0)
        let reads = Mutex(0)
        let hive = try await HTTPStub { _, request in
            if request.hasPrefix("GET /api/strut-devices/tribes ") {
                // The first read waits until the link has been made.
                if reads.withLock({ $0 += 1; return $0 }) == 1 {
                    asked.signal()
                    answer.wait()
                }
                return (200, #"{"jamie":{"pubkey":"\#(jamie)","alias":"Jamie"},"tribes":[]}"#)
            }
            return (200, #"{"jamie":{"pubkey":"\#(jamie)","alias":"Jamie"},"tribe":{"pubkey":"\#(tribe)","host":"h","workspace":"acme"}}"#)
        }
        defer { hive.stop() }
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:\(hive.port)")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile, renewNow: false)
        let reading = Task { await stadeum.readJamieLinks() }
        await withCheckedContinuation { done in DispatchQueue.global().async { asked.wait(); done.resume() } }
        try await stadeum.setJamie(stadeum.live.first, for: Tribe(pubkey: tribe, host: "h", isOwner: true))
        answer.signal()
        _ = await reading.value
        #expect(stadeum.jamiePick(of: tribe) == "acme")
        await stadeum.readJamieLinks(ifOlderThan: 60)
        #expect(reads.withLock { $0 } == 2 && stadeum.jamiePick(of: tribe) == "")
        stadeum.close()
    }

    @Test func theWorkspacesAppsAreReadAtOnceAndOneThatCannotBeKeepsItsLast() async throws {
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme"), Self.peer("globex", "Globex")])
            .write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile)
        stadeum.apps = [WorkspaceApp(peer: "globex", name: "old", title: "Old", about: nil)]
        await stadeum.readApps(own: nil, pinned: { peer in
            guard peer.id == "acme" else { throw PeelError("unreachable") }
            return [WorkspaceApp(peer: "acme", name: "zeta", title: "Zeta", about: nil),
                    WorkspaceApp(peer: "acme", name: "alpha", title: "Alpha", about: nil)]
        })?.value
        #expect(stadeum.apps.map(\.id) == ["@acme/alpha", "@globex/old", "@acme/zeta"])
        #expect(!stadeum.readingApps && stadeum.unreadApps == ["globex"])
        #expect(stadeum.apps.first?.caption(showsSource: true) == "@acme" && stadeum.apps.first?.matches("acme") == true)
        stadeum.close()
    }

    @Test func theOwnAppsListFirstAndKeptRecordsShowAtOnceUntilTheWorkspaceAnswers() async throws {
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme"), Self.peer("globex", "Globex")])
            .write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile)
        var kept: [PinnedAppRecord] = []
        stadeum.pinnedIDs = { ["@acme/board", "@globex/wiki", "@gone/old"] }
        stadeum.saveRecords = { kept = $0 }
        stadeum.seed(records: [PinnedAppRecord(WorkspaceApp(peer: "acme", name: "board", title: "Old name", about: nil)),
                               PinnedAppRecord(WorkspaceApp(peer: "globex", name: "wiki", title: "Wiki", about: nil)),
                               PinnedAppRecord(WorkspaceApp(peer: "gone", name: "old", title: "Old", about: nil))])
        // Only workspaces in use are seeded, and marked as not yet read.
        #expect(stadeum.apps.map(\.id) == ["@acme/board", "@globex/wiki"] && stadeum.apps.allSatisfy(\.refreshing))
        await stadeum.readApps(own: { [WorkspaceApp(peer: nil, name: "zed", title: "Zed", about: nil)] }, pinned: { peer in
            if peer.id == "globex" { throw AppsReadFailure(status: 403) }
            return [WorkspaceApp(peer: "acme", name: "board", title: "Board", about: nil)]
        })?.value
        // Own first; the renamed app is as read; the refused workspace's app is gone, with its record.
        #expect(stadeum.apps.map(\.id) == ["zed", "@acme/board"] && stadeum.apps.allSatisfy { !$0.refreshing })
        #expect(stadeum.apps.last?.title == "Board")
        #expect(kept.map(\.id) == ["@acme/board"] && kept.first?.title == "Board")
        // A workspace that merely timed out keeps its kept app, still refreshing.
        stadeum.seed(records: [PinnedAppRecord(WorkspaceApp(peer: "globex", name: "wiki", title: "Wiki", about: nil))])
        stadeum.pinnedIDs = { ["@acme/board", "@globex/wiki"] }
        await stadeum.readApps(own: nil, pinned: { peer in
            if peer.id == "globex" { throw PeelError("timed out") }
            return [WorkspaceApp(peer: "acme", name: "board", title: "Board", about: nil)]
        })?.value
        #expect(stadeum.apps.map(\.id) == ["@acme/board", "@globex/wiki"] && stadeum.apps.last?.refreshing == true)
        #expect(kept.map(\.id) == ["@acme/board", "@globex/wiki"])
        // Disconnecting lets the records go.
        stadeum.disconnect()
        #expect(kept.isEmpty && stadeum.pinnedRecords.isEmpty && stadeum.apps.isEmpty)
        stadeum.close()
    }

    @Test func aFastWorkspacesAppsShowBeforeASlowOneAnswers() async throws {
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme"), Self.peer("globex", "Globex")])
            .write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile)
        let release = Mutex(false)
        let reading = stadeum.readApps(own: nil, pinned: { peer in
            if peer.id == "globex" {
                while !release.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            }
            return [WorkspaceApp(peer: peer.id, name: "app", title: "App", about: nil)]
        })
        var waited = 0
        while stadeum.apps.isEmpty, waited < 500 { try await Task.sleep(for: .milliseconds(10)); waited += 1 }
        #expect(stadeum.apps.map(\.id) == ["@acme/app"] && stadeum.readingApps)
        release.withLock { $0 = true }
        await reading?.value
        #expect(stadeum.apps.map(\.id) == ["@acme/app", "@globex/app"] && !stadeum.readingApps)
        stadeum.close()
    }

    @Test func aReadAskedAgainWithTheSameKeyJoinsTheOneUnderWay() async throws {
        let profile = try profile()
        try link(hive: URL(string: "http://127.0.0.1:9")!, peers: [Self.peer("acme", "Acme")]).write(to: profile.hive)
        let stadeum = Stadeum()
        stadeum.open(profile)
        let release = Mutex(false)
        let fetches = Mutex(0)
        let pinned: @Sendable (StadeumPeer) async throws -> [WorkspaceApp] = { peer in
            fetches.withLock { $0 += 1 }
            while !release.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
            return [WorkspaceApp(peer: peer.id, name: "app", title: "App", about: nil)]
        }
        let first = stadeum.readApps(own: nil, key: "k", pinned: pinned)
        let second = stadeum.readApps(own: nil, key: "k", pinned: pinned)
        #expect(first == second)
        // No key, or another: a new read, which replaces the one under way.
        let forced = stadeum.readApps(own: nil, key: nil, pinned: pinned)
        #expect(forced != first)
        release.withLock { $0 = true }
        await forced?.value
        #expect(stadeum.apps.map(\.id) == ["@acme/app"] && !stadeum.readingApps)
        stadeum.close()
    }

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
    /// the org's strut, at the view it names, with the token; a page loaded
    /// again goes where it moved to, with the token, while that is strut's UI.
    @Test func aLinkToAnotherAppOpensItAloneOnTheOrgsStrutWithTheToken() throws {
        let request = OrgPageRequest(url: URL(string: "https://acme.sphinx.chat/lab/?app=x&solo=1")!, token: "t", peer: "acme", workspace: "Acme")
        let board = URL(string: "https://acme.sphinx.chat/lab/?app=board&input=v%3D1")!
        let link = try #require(request.appLink(board, from: request.url))
        let there = try #require(request.request(for: link))
        #expect(there.url?.absoluteString == "https://acme.sphinx.chat/lab/?app=board&input=v%3D1&solo=1")
        #expect(there.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        // From a file (words an org or a model wrote), none.
        #expect(request.appLink(board, from: URL(string: "https://acme.sphinx.chat/lab/?artifact=%2Fjobs%2Fj%2Ffiles%2Fr.md&solo=1")!) == nil)
        // Another service on the host, no app, or the org's own peer's app: no link.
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

    /// The Jamies a sweep marks: Hive's in each tribe the paired org links,
    /// and each box's in each tribe the person added there. A box with no
    /// Sphinx host ready has no Jamie to mark.
    @Test func theSweepMarksHivesJamieAndEachBoxs() {
        let hive = JamieLinks(jamie: JamieAccount(pubkey: "hive-jamie", alias: "Jamie"),
                              tribes: [JamieLink(pubkey: "tribe-a", host: "tribes.test", workspace: "acme")])
        let boxes = [BoxPlaces(jamie: "box-jamie", tribes: ["tribe-c", "tribe-b"]),
                     BoxPlaces(jamie: nil, tribes: ["tribe-d"])]
        let said = { (jamies: [(member: String, tribe: String)]) in jamies.map { "\($0.member) \($0.tribe)" } }
        #expect(said(JamieSweep.jamies(hive: hive, boxes: boxes))
            == ["hive-jamie tribe-a", "box-jamie tribe-b", "box-jamie tribe-c"])
        #expect(said(JamieSweep.jamies(hive: nil, boxes: boxes)) == ["box-jamie tribe-b", "box-jamie tribe-c"])
    }
}

/// Whose Hive's Jamie is, on a tribe's list with no link of the person's
/// (`JamieApprovals.isOthers`): what the "an org you didn't pick" warning
/// goes by (`AppModel.othersJamie`).
struct JamieLeavingTests {
    private let club = strangerKey
    private let jamie = key3G
    private let removed = Date(timeIntervalSince1970: 1_000)

    private func member(pending: Bool = false) -> TribeMember {
        TribeMember(alias: "Jamie", photoURL: nil, pubkey: jamie, pending: pending)
    }

    /// The bug: moving a tribe from an org to a box unlinks it while Hive's
    /// Jamie is still on the list, and Peel said someone else had linked
    /// it. A Jamie the person took out a moment ago is their own, leaving,
    /// whatever case its key and the tribe's are spelled in.
    @Test func aJamieJustTakenOutIsNotSomeoneElses() {
        var approvals = JamieApprovals()
        #expect(approvals.isOthers(member(), jamie: jamie, in: club, now: removed))
        approvals.leaving[JamieApprovals.key(club.uppercased(), jamie.uppercased())] = removed
        #expect(!approvals.isOthers(member(), jamie: jamie, in: club, now: removed))
        #expect(!approvals.isOthers(member(), jamie: jamie, in: club, now: removed.addingTimeInterval(59)))
    }

    /// What taking Jamie out must never hide: Jamie asking to join (the
    /// owner's approval is what sends the tribe to that org), Jamie still
    /// in a minute later (it did not leave, or someone linked the tribe
    /// since), Jamie in another tribe, and a clock set back.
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
