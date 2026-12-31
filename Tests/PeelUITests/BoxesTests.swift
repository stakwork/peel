import Foundation
import os
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The strut boxes the Mac and the iPhone share (`Boxes`): a link signed
/// only on the person's yes and kept, renewed when due, let go when its
/// member removed it, a refused token renewed once before a box opens, its
/// apps listed and opened as its member, and Talk to Jamie on a box that
/// takes calls.
/// Each against a stand-in strut on this machine, from a development profile.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct BoxesTests {
    /// The test's profile folder, removed with it.
    private let folder = TempProfile()

    /// A development profile in the test's own folder.
    private func profile() throws -> Profile {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        return Profile(developmentAt: folder.url)
    }

    /// Waits for `done`, a few seconds at most.
    private func until(_ done: () -> Bool) async {
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// A model on `profile` whose account signs as `02ab`, counting its signatures.
    private func boxes(on profile: Profile, signed: OSAllocatedUnfairLock<Int>) -> Boxes {
        let boxes = Boxes()
        boxes.sign = { _ in
            signed.withLock { $0 += 1 }
            return VisitorSignature(key: "02ab", sig: "1f")
        }
        boxes.accountName = { "Ada on Sphinx" }
        boxes.open(profile)
        return boxes
    }

    /// No signs nothing and asks nothing; yes signs once, posts the link
    /// with the account's name, and keeps the box the answer names.
    @Test func aBoxIsLinkedOnlyOnTheYes() async throws {
        let stub = try await HTTPStub(reply: { _, _ in BoxFixture.answer(exp: BoxFixture.later) })
        defer { stub.stop() }
        let profile = try profile()
        let signed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = boxes(on: profile, signed: signed)
        defer { boxes.close() }
        let offer = try #require(BoxLinkOffer(box: "http://127.0.0.1:\(stub.port)",
                                              challenge: BoxFixture.challenge(host: "127.0.0.1", exp: BoxFixture.later)))
        boxes.take(offer)
        #expect(boxes.asking == offer)
        boxes.decline()
        #expect(boxes.asking == nil && boxes.accept() == nil)
        #expect(signed.withLock { $0 } == 0 && stub.requests.isEmpty)

        boxes.take(offer)
        await boxes.accept()?.value
        #expect(boxes.asking == nil && boxes.linking == nil && boxes.problem == nil)
        #expect(signed.withLock { $0 } == 1)
        #expect(HTTPStub.jsonBody(of: try #require(stub.requests.first))?["name"] == "Ada on Sphinx")
        #expect(boxes.links.map(\.actor) == ["ada-3f9a"] && boxes.links.first?.url == offer.box)
        #expect(try Self.kept(profile) == boxes.links.map(\.token))
    }

    /// The tokens of the boxes `profile` keeps.
    private static func kept(_ profile: Profile) throws -> [String] {
        try BoxLink.read(from: profile.boxes).map(\.token)
    }

    /// What the account kept that cannot be read is never written over: a
    /// link is refused rather than kept in place of every box there.
    @Test func boxesThatCannotBeReadAreNeverWrittenOver() async throws {
        let stub = try await HTTPStub(reply: { _, _ in BoxFixture.answer(exp: BoxFixture.later) })
        defer { stub.stop() }
        let profile = try profile()
        try profile.boxes.write(Data("not what Peel keeps".utf8))
        let signed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = boxes(on: profile, signed: signed)
        defer { boxes.close() }
        #expect(boxes.links.isEmpty && boxes.problem != nil)
        boxes.take(try #require(BoxLinkOffer(box: "http://127.0.0.1:\(stub.port)",
                                             challenge: BoxFixture.challenge(host: "127.0.0.1", exp: BoxFixture.later))))
        #expect(boxes.accept() == nil && boxes.problem?.contains("couldn't read") == true)
        #expect(signed.withLock { $0 } == 0 && stub.requests.isEmpty)
        #expect(try profile.boxes.read() == Data("not what Peel keeps".utf8))
    }

    /// A link Peel will not sign is said, and never asked.
    @Test func aLinkForAnotherHostIsNeverAsked() throws {
        let boxes = boxes(on: try profile(), signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        boxes.take(try #require(BoxLinkOffer(box: "https://box.example.com",
                                             challenge: BoxFixture.challenge(host: "evil.example.com", exp: BoxFixture.later))))
        #expect(boxes.asking == nil && boxes.problem?.contains("evil.example.com") == true)
    }

    /// As the account opens, a box due is renewed and kept with its new
    /// token; one whose member removed the link there (`403 not_linked`) is
    /// let go and said, and gone from what is kept.
    @Test func aDueBoxIsRenewedAndAnUnlinkedOneLetGo() async throws {
        let renews = try await Self.strut(token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) })
        let unlinked = try await Self.strut(token: { _ in (403, #"{"error":"not_linked: sphinx:02ab is not linked"}"#) })
        defer { renews.stop(); unlinked.stop() }
        let profile = try profile()
        let dayAgo = Date().addingTimeInterval(-90_000)
        try BoxLink.write([BoxFixture.box("http://127.0.0.1:\(renews.port)", renewedAt: dayAgo, exp: dayAgo.addingTimeInterval(7 * 86_400)),
                           BoxFixture.box("http://127.0.0.1:\(unlinked.port)", renewedAt: dayAgo, exp: dayAgo.addingTimeInterval(7 * 86_400))], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        await until { boxes.links.count == 1 && boxes.links.first?.token == "strut-person.renewed" }
        #expect(boxes.links.map(\.url.port) == [Int(renews.port)])
        #expect(boxes.notice?.contains("removed Peel's link") == true)
        #expect(try Self.kept(profile) == ["strut-person.renewed"])
    }

    /// A box that refuses the token kept (401) is renewed once and opens
    /// with the new one, as the first request's bearer; one whose renewal
    /// says the link is gone does not open and is let go.
    @Test func aRefusedTokenIsRenewedOnceBeforeTheBoxOpens() async throws {
        let linked = OSAllocatedUnfairLock(initialState: true)
        let stub = try await Self.strut(token: { _ in
            linked.withLock { $0 } ? (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) : (403, #"{"error":"not_linked: gone"}"#)
        }, apps: { request in
            request.contains("Bearer strut-person.renewed") ? (200, #"{"apps":[]}"#) : (401, #"{"error":"no longer linked"}"#)
        })
        defer { stub.stop() }
        let profile = try profile()
        let base = "http://127.0.0.1:\(stub.port)/lab"
        try BoxLink.write([BoxFixture.box(base, renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        let page = try await boxes.home(of: try #require(boxes.links.first))
        #expect(page.token == "strut-person.renewed" && page.url.absoluteString == base + "/")
        #expect(page.request.value(forHTTPHeaderField: "Authorization") == "Bearer strut-person.renewed")
        #expect(boxes.shows(page) && boxes.links.first?.token == "strut-person.renewed")

        linked.withLock { $0 = false }
        try BoxLink.write([BoxFixture.box(base, renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))], to: profile.boxes)
        boxes.open(profile)
        #expect(await boxes.page(of: try #require(boxes.links.first)) == nil)
        #expect(boxes.links.isEmpty && boxes.notice?.contains("removed Peel's link") == true)
        #expect(!boxes.shows(page))
    }

    /// A box's apps (docs/box-apps.md) are read as its member, a refused
    /// token renewed once: every app it lists, pinned as a tab or not, but
    /// a library, each under the box's own key; one opens alone on the box's
    /// UI with the token as its bearer, never in its address. A box that
    /// does not answer keeps what it listed and is named; one that refuses
    /// lists none; one forgotten takes its apps with it.
    @Test func aBoxsAppsAreListedAndOpenedAsItsMember() async throws {
        let answer = OSAllocatedUnfairLock(initialState: 200)
        let stub = try await Self.strut(token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) }, apps: { request in
            guard request.contains("Bearer strut-person.renewed") else { return (401, #"{"error":"unauthorized"}"#) }
            let status = answer.withLock { $0 }
            guard status == 200 else { return (status, #"{"error":"not now"}"#) }
            return (200, #"{"apps":[{"name":"canvas","title":"Infinite Canvas","activeVersion":"v4"},"#
                + #"{"name":"board","title":"Board","pinned":true},{"name":"strut/views","title":"Views","publisher":"strut"}]}"#)
        })
        defer { stub.stop() }
        let profile = try profile()
        let base = "http://127.0.0.1:\(stub.port)"
        try BoxLink.write([BoxFixture.box(base, renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))], to: profile.boxes)
        let signed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = boxes(on: profile, signed: signed)
        defer { boxes.close() }
        let box = try #require(boxes.links.first)

        await boxes.readApps().value
        #expect(boxes.listedApps.map(\.name) == ["canvas", "board"])
        #expect(boxes.listedApps.map(\.id) == ["box:\(base)#canvas", "box:\(base)#board"])
        #expect(boxes.app(on: box.url, name: "canvas")?.version == "v4")
        #expect(signed.withLock { $0 } == 1 && boxes.unreadApps.isEmpty)

        let page = try await boxes.page(of: box, app: "canvas", title: "Infinite Canvas")
        #expect(page.url.absoluteString == base + "/?app=canvas&solo=1")
        #expect(page.request.value(forHTTPHeaderField: "Authorization") == "Bearer strut-person.renewed")
        #expect(!page.url.absoluteString.contains("strut-person") && boxes.shows(page))
        #expect(page.preview == nil)

        // A version not live yet: `name@vN`, said to be a preview; never one strut would not give.
        let preview = try await boxes.page(of: box, app: "canvas", title: "Infinite Canvas", version: "v5", live: "v4")
        #expect(preview.url.absoluteString == base + "/?app=canvas%40v5&solo=1")
        #expect(preview.preview == OrgPageRequest.Preview(shown: "v5", live: "v4"))
        #expect(preview.request.value(forHTTPHeaderField: "Authorization") == "Bearer strut-person.renewed")
        await #expect(throws: PeelError.self) { try await boxes.page(of: box, app: "canvas", title: "Infinite Canvas", version: "v5&public=1") }

        answer.withLock { $0 = 503 }
        await boxes.readApps().value
        #expect(boxes.listedApps.map(\.name) == ["canvas", "board"] && boxes.unreadApps == [box.url])
        answer.withLock { $0 = 403 }
        await boxes.readApps().value
        #expect(boxes.listedApps.isEmpty && boxes.unreadApps.isEmpty)

        answer.withLock { $0 = 200 }
        await boxes.readApps().value
        boxes.forget(box)
        #expect(boxes.apps.isEmpty && boxes.listedApps.isEmpty && boxes.app(on: box.url, name: "canvas") == nil)
    }

    /// A box's app that keeps its data there, added to this Mac, is listed
    /// once, as the Mac's, with its star and its place in Recent; any other
    /// app stays listed beside one of the same name here.
    @Test func anAppRunOnThisMacIsListedOnce() async throws {
        let stub = try await Self.strut(token: { _ in (200, BoxFixture.answer(exp: BoxFixture.later)) }, apps: { _ in
            (200, #"{"apps":[{"name":"acme/film/creator","title":"Creator","shared":true},{"name":"acme/shop/till","title":"Till"}]}"#)
        })
        defer { stub.stop() }
        let profile = try profile()
        let base = "http://127.0.0.1:\(stub.port)"
        try BoxLink.write([BoxFixture.box(base, renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))], to: profile.boxes)
        let model = AppModel(platform: .stub(), profile: profile)
        model.boxes.open(profile)
        defer { model.boxes.close() }
        await model.boxes.readApps().value
        let box = try #require(model.boxes.links.first)
        let there = try #require(model.boxes.app(on: box.url, name: "acme/film/creator"))
        #expect(there.shared && there.package == "acme/film" && model.apps.count == 2)
        model.setPinned(there, true)
        model.noteOpenedApp(there.id)
        model.destination = AppModel.Destination.showing(there)

        func here(_ name: String, from home: String?, shared: Bool = false) throws -> WorkspaceApp {
            try #require(WorkspaceApp(peer: nil, entry: Data(#"{"name":"\#(name)","title":"Here"}"#.utf8))).added(from: home, shared: shared)
        }
        // One of the same name made here, or added from another server, is another app.
        for home in [nil, "elsewhere"] {
            model.localApps.apps = [try here(there.name, from: home)]
            #expect(model.apps.count == 3 && model.copy(of: there) == nil)
            model.moveToCopies()
            #expect(model.isPinned(there))
        }
        // The till keeps its data where it runs: two apps.
        let mine = try here(there.name, from: box.peerID, shared: true)
        model.localApps.apps = [mine, try here("acme/shop/till", from: box.peerID)]
        #expect(model.copy(of: there) == mine && model.server(of: mine) == box)
        let till = try #require(model.boxes.app(on: box.url, name: "acme/shop/till"))
        #expect(model.copy(of: till) == nil && model.here(till)?.name == till.name)
        let listed: [String] = model.apps.map(\.id).sorted()
        #expect(listed == ["acme/film/creator", "acme/shop/till", WorkspaceApp.id(box: box.url, name: "acme/shop/till")])

        model.moveToCopies()
        #expect(model.favoriteApps == [mine] && model.recentApps == [mine])
        #expect(model.destination == AppModel.Destination.showing(mine))
        model.move(mine, to: there)
        #expect(model.isPinned(there) && !model.isPinned(mine))
        #expect(model.destination == AppModel.Destination.showing(there))
    }

    /// A package is what the box's catalog holds as its latest, read with
    /// the member's token; none there, or no catalog, is nil.
    @Test func aBoxsPackageIsItsLatest() async throws {
        let catalog = OSAllocatedUnfairLock(initialState: (200, #"{"channels":{"stable":{"acme/film":"sha256:01"},"main":{"acme/film":"sha256:02"}}}"#))
        let stub = try await HTTPStub { _, request in
            let line = request.components(separatedBy: "\r\n").first ?? ""
            guard request.contains("Bearer ") else { return (401, "{}") }
            if line.contains(" /packages/catalog ") { return catalog.withLock { $0 } }
            if line.contains(" /packages/acme/film/archive?digest=sha256:02&format=zip ") { return (200, "the zip") }
            return (404, "{}")
        }
        defer { stub.stop() }
        let profile = try profile()
        try BoxLink.write([BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        let box = try #require(boxes.links.first)
        #expect(try await boxes.package("acme/film", on: box) == Data("the zip".utf8))
        #expect(try await boxes.package("acme/other", on: box) == nil)
        catalog.withLock { $0 = (404, #"{"error":"published nothing yet"}"#) }
        #expect(try await boxes.package("acme/film", on: box) == nil)
        catalog.withLock { $0 = (500, #"{"error":"disk full"}"#) }
        await #expect(throws: PeelError.self) { try await boxes.package("acme/film", on: box) }
    }

    /// A box's places (docs/jamie-tribes.md, "From a box") are read, added
    /// to and removed from as its member, with the token kept; one the box
    /// no longer takes (401) is renewed once and the call made again with
    /// the new token. A read that fails says why and keeps what was read;
    /// a box forgotten takes its places with it. Only a tribe added here
    /// names its box's Jamie for approval, never one the box's list names.
    @Test func aBoxsPlacesAreReadAndChangedAsItsMember() async throws {
        let tribe = String(repeating: "ab", count: 33), jamie = String(repeating: "0c", count: 33)
        let theirs = String(repeating: "cd", count: 33)
        let held = OSAllocatedUnfairLock<Set<String>>(initialState: [theirs])
        let failing = OSAllocatedUnfairLock(initialState: false)
        let stub = try await Self.strut(token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) }, places: { request in
            guard request.contains("Bearer strut-person.renewed") else { return (401, #"{"error":"unauthorized"}"#) }
            if failing.withLock({ $0 }) { return (500, #"{"error":"the box is restarting"}"#) }
            if request.hasPrefix("POST ") {
                held.withLock { _ = $0.insert(HTTPStub.jsonBody(of: request)?["key"] ?? "") }
                return (200, #"{"place":{"host":"sphinx","key":"\#(tribe)","link":"l","account":"sphinx:02ab","at":1},"account":"sphinx:\#(jamie)"}"#)
            }
            if request.hasPrefix("DELETE ") { return (200, #"{"removed":\#(held.withLock { $0.remove(tribe) != nil })}"#) }
            let places = held.withLock { $0 }.map { #"{"host":"sphinx","key":"\#($0)","link":"l","account":"sphinx:02ab","at":1}"# }
            return (200, #"{"hosts":[{"host":"sphinx","account":"sphinx:\#(jamie)"}],"places":[\#(places.joined(separator: ","))]}"#)
        })
        defer { stub.stop() }
        let profile = try profile()
        try BoxLink.write([BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))],
                          to: profile.boxes)
        let signed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = boxes(on: profile, signed: signed)
        defer { boxes.close() }
        let box = try #require(boxes.links.first)

        await boxes.readPlaces()
        #expect(boxes.places[box.url] == BoxPlaces(jamie: jamie, tribes: [theirs]))
        #expect(boxes.links.first?.token == "strut-person.renewed" && signed.withLock { $0 } == 1)
        // A tribe the box's own list names, but not added here: its Jamie is never approved unasked.
        #expect(boxes.jamiesAdded(in: theirs).isEmpty)

        let record = Tribe(pubkey: tribe, name: "Builders", host: "tribes.example.com", isOwner: true)
        #expect(try await boxes.addJamie(to: record, from: box) == jamie)
        #expect(boxes.places[box.url]?.tribes == [theirs, tribe] && boxes.jamiesAdded(in: tribe) == [jamie])
        let posted = try #require(stub.requests.last { $0.hasPrefix("POST /people/places ") })
        #expect(HTTPStub.jsonBody(of: posted) == ["host": "sphinx", "key": tribe, "link": try #require(record.link), "name": "Builders"])
        #expect(try await boxes.removeJamie(from: tribe, on: box) == jamie)
        #expect(boxes.places[box.url]?.tribes == [theirs] && held.withLock { $0 } == [theirs])
        #expect(boxes.jamiesAdded(in: tribe).isEmpty)
        #expect(try await boxes.removeJamie(from: tribe, on: box) == nil)
        #expect(signed.withLock { $0 } == 1)

        failing.withLock { $0 = true }
        await boxes.readPlaces()
        #expect(boxes.placesProblems[box.url]?.contains("restarting") == true)
        #expect(boxes.places[box.url] == BoxPlaces(jamie: jamie, tribes: [theirs]))
        boxes.forget(box)
        #expect(boxes.places.isEmpty && boxes.placesProblems.isEmpty)
    }

    /// A box's Jamie in a group call (docs/jamie-calls.md, "From a box"):
    /// asked in as the member only once the box says it is ready on the
    /// call server's LiveKit, never while it loads; the person's own ticket
    /// from whichever box has Jamie in the room, the first to give one, and
    /// none after the wait when a box is slow: the join never waits on it.
    @Test func aBoxsJamieComesIntoACallOnlyWhenReadyAndGivesThePersonsTicket() async throws {
        let callServer = "127.0.0.1:7880"
        let call = try CallLink.new(server: callServer, audioOnly: true, encrypted: true), room = call.room
        let ticket = #"{"url":"ws://127.0.0.1:7880","room":"\#(room)","token":"t","identity":"box_0123456789abcdef0123456789abcdef","agent":"jamie_ab12"}"#
        let voice = { (ready: Bool, inRoom: Bool, slow: Bool) -> @Sendable (String) -> (Int, String) in
            { request in
                if request.hasPrefix("GET ") { return (200, #"{"group":\#(ready),"livekit":"ws://127.0.0.1:7880"}"#) }
                if request.contains("/voice/calls/ticket") {
                    if slow { Thread.sleep(forTimeInterval: 3) }
                    return inRoom && HTTPStub.jsonBody(of: request)?["room"] == room ? (200, ticket) : (404, #"{"error":"not in that call"}"#)
                }
                return (200, #"{"agent":"jamie-1","encrypted":true}"#)
            }
        }
        let renewed: @Sendable (String) -> (Int, String) = { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) }
        let inCall = try await Self.strut(token: renewed, voice: voice(true, true, false))
        let slow = try await Self.strut(token: renewed, voice: voice(true, false, true))
        let loading = try await Self.strut(token: renewed, voice: voice(false, false, false))
        defer { [inCall, slow, loading].forEach { $0.stop() } }
        let profile = try profile()
        try BoxLink.write([inCall, slow, loading].map { BoxFixture.box("http://127.0.0.1:\($0.port)", renewedAt: Date(),
                                                                       exp: Date().addingTimeInterval(7 * 86_400)) }, to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        let (inCallBox, loadingBox) = (boxes.links[0], boxes.links[2])
        let link = try CallLink.new(server: callServer, audioOnly: true, encrypted: true)

        try await boxes.startCall(on: inCallBox, link: link, record: true, callServer: callServer)
        let asked = try #require(inCall.requests.last { $0.hasPrefix("POST /voice/calls ") })
        #expect(asked.contains("Bearer \(inCallBox.token)") && asked.contains(#""room":"\#(link.room)""#))
        #expect(boxes.calls[inCallBox.url]?.joins(callServer: callServer) == true)
        let refused = await #expect(throws: PeelError.self) {
            try await boxes.startCall(on: loadingBox, link: link, record: false, callServer: callServer)
        }
        #expect(refused?.description.contains("can't join calls yet") == true)
        #expect(!loading.requests.contains { $0.hasPrefix("POST ") })

        let clock = ContinuousClock()
        let started = clock.now
        let mine = await boxes.callTicket(for: call, name: "Ada", callServer: callServer)
        #expect(mine?.identity == "box_0123456789abcdef0123456789abcdef")
        // The box that gave it is the one whose Jamie's screen may be its app there.
        #expect(await boxes.screen(try #require(URL(string: "http://127.0.0.1:\(inCall.port)/?app=canvas")), in: call, from: "jamie_ab12") != nil)
        #expect(await boxes.screen(try #require(URL(string: "http://127.0.0.1:\(slow.port)/?app=canvas")), in: call, from: "jamie_ab12") == nil)
        let other = try CallLink.new(server: callServer, audioOnly: true, encrypted: true)
        #expect(await boxes.callTicket(for: other, name: "Ada", callServer: callServer, wait: .milliseconds(300)) == nil)
        #expect(clock.now - started < .seconds(2))
        // A box still loading, or on another call server's LiveKit, has no Jamie in this call: it is not told the room.
        #expect(!loading.requests.contains { $0.contains("/voice/calls/ticket") })
        let elsewhere = inCall.requests.count
        #expect(await boxes.callTicket(for: call, name: "Ada", callServer: "calls.example.com") == nil)
        #expect(inCall.requests.count == elsewhere)
    }

    /// A box that says it can't record on the canvas (stadeum
    /// plans/call-canvas.md §8) is not offered it, and a call asked to
    /// record there brings its Jamie without; one from before says nothing
    /// and is asked as before.
    @Test func aBoxThatCantRecordIsNeverAskedTo() async throws {
        let callServer = "127.0.0.1:7880"
        let voice = { (record: String) -> @Sendable (String) -> (Int, String) in
            { request in
                request.hasPrefix("GET ")
                    ? (200, #"{"group":true,"livekit":"ws://127.0.0.1:7880"\#(record)}"#)
                    : (200, #"{"agent":"jamie-1","encrypted":true}"#)
            }
        }
        let renewed: @Sendable (String) -> (Int, String) = { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) }
        let cant = try await Self.strut(token: renewed, voice: voice(#","record":false"#))
        let older = try await Self.strut(token: renewed, voice: voice(""))
        defer { [cant, older].forEach { $0.stop() } }
        let profile = try profile()
        try BoxLink.write([cant, older].map { BoxFixture.box("http://127.0.0.1:\($0.port)", renewedAt: Date(),
                                                              exp: Date().addingTimeInterval(7 * 86_400)) }, to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        await boxes.readCalls()
        #expect(!boxes.records(on: boxes.links[0]) && boxes.records(on: boxes.links[1]))

        for (stub, (box, records)) in zip([cant, older], zip(boxes.links, [false, true])) {
            try await boxes.startCall(on: box, link: try CallLink.new(server: callServer, audioOnly: true, encrypted: true),
                                      record: true, callServer: callServer)
            let asked = try #require(stub.requests.last { $0.hasPrefix("POST /voice/calls ") })
            #expect(asked.contains(#""record":true"#) == records)
        }
    }

    /// Jamie's screen (stadeum plans/call-canvas.md §6.5) opens as the
    /// app it names on the linked box whose Jamie is in that call, shared
    /// by that Jamie, as the box's member: strut's UI showing that app alone
    /// at that view, the token as its bearer once the box takes it. Shared
    /// by anyone else (anyone can take Jamie's name and attributes), in any
    /// other call (the same room with another key, or none, included), or
    /// on any other address, it opens nothing and asks no box.
    @Test func jamiesScreenOpensOnTheBoxInTheCallAsItsMember() async throws {
        let renewed: @Sendable (String) -> (Int, String) = { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) }
        let voice: @Sendable (String) -> (Int, String) = { request in
            request.hasPrefix("GET ") ? (200, #"{"group":true,"livekit":"ws://127.0.0.1:7880"}"#) : (200, #"{"agent":"jamie-1","encrypted":true}"#)
        }
        let stub = try await Self.strut(token: renewed, voice: voice)
        defer { stub.stop() }
        let profile = try profile()
        let kept = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([kept], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        let screen = try #require(URL(string: "http://127.0.0.1:\(stub.port)/?app=stadeum%2Fcanvas%2Fcanvas&input=present%3Dcall-1"))
        let link = try CallLink.new(server: "127.0.0.1:7880", audioOnly: true, encrypted: true)
        #expect(await boxes.screen(screen, in: link, from: "jamie-1") == nil)
        #expect(boxes.jamiesApp(screen, in: link, from: "jamie-1") == nil)

        try await boxes.startCall(on: boxes.links[0], link: link, record: false, callServer: "127.0.0.1:7880")
        #expect(boxes.jamiesApp(screen, in: link, from: "jamie-1")?.box == boxes.links[0].url)
        #expect(boxes.jamiesApp(screen, in: link, from: "Jamie__a1b2") == nil)
        #expect(boxes.jamiesApp(try #require(URL(string: "https://evil.example/?app=canvas&input=call%3Dx")), in: link, from: "jamie-1") == nil)
        let page = try #require(await boxes.screen(screen, in: link, from: "jamie-1"))
        #expect(page.url.absoluteString == "http://127.0.0.1:\(stub.port)/?app=stadeum%2Fcanvas%2Fcanvas&input=present%3Dcall-1&solo=1")
        #expect(page.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(kept.token)")
        #expect(boxes.shows(page))
        #expect(stub.requests.contains { $0.hasPrefix("GET /apps ") && $0.contains("Bearer \(kept.token)") })

        let asked = stub.requests.count
        let keyless = try #require(CallLink(link: link.url.absoluteString.components(separatedBy: "#")[0], server: "127.0.0.1:7880"))
        #expect(keyless.room == link.room && keyless.encryptionKey == nil)
        #expect(await boxes.screen(screen, in: link, from: "Jamie__a1b2") == nil)
        #expect(await boxes.screen(screen, in: keyless, from: "jamie-1") == nil)
        #expect(await boxes.screen(screen, in: try CallLink.new(server: "127.0.0.1:7880", audioOnly: true, encrypted: true), from: "jamie-1") == nil)
        #expect(await boxes.screen(try #require(URL(string: "https://strut.other.example/?app=canvas")), in: link, from: "jamie-1") == nil)
        #expect(stub.requests.count == asked)
    }

    /// A box Jamie's deliverable in a tribe (docs/jamie-tribes.md, "From a
    /// box") opens on the box linked at the address its post named, as its
    /// member: strut's UI there showing it alone, the token checked first,
    /// then the page's bearer and never in its address. One naming any other
    /// address opens nothing and asks no box.
    @Test func aBoxsDeliverableOpensOnTheBoxItsPostNamedAsItsMember() async throws {
        let stub = try await Self.strut(token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) })
        defer { stub.stop() }
        let profile = try profile()
        let base = "http://127.0.0.1:\(stub.port)"
        let kept = BoxFixture.box(base, renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([kept], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        let box = try #require(URL(string: base))

        let plan = try #require(await boxes.page(showing: .box(box, .file("/jobs/j7/files/plan.md")), title: "Plan"))
        #expect(plan.url.absoluteString == base + "/?artifact=%2Fjobs%2Fj7%2Ffiles%2Fplan.md&solo=1")
        #expect(plan.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(kept.token)")
        #expect(plan.title == "Plan" && boxes.shows(plan))
        #expect(stub.requests.contains { $0.hasPrefix("GET /apps ") && $0.contains("Bearer \(kept.token)") })
        let board = try #require(await boxes.page(showing: .box(box, .app("acme/board@v3")), title: "Board"))
        #expect(board.url.absoluteString == base + "/?app=acme%2Fboard%40v3&solo=1")

        let asked = stub.requests.count
        for other in ["http://localhost:\(stub.port)", base + "/lab", "https://strut.acme.example"] {
            let elsewhere = AgentArtifact.Handle.box(try #require(URL(string: other)), .file("/jobs/j7/files/plan.md"))
            #expect(await boxes.page(showing: elsewhere, title: "Plan") == nil, Comment(rawValue: other))
        }
        #expect(stub.requests.count == asked)
    }

    /// The Mac follows a server's link onto its strut (docs/box-agent-peer.md):
    /// told after a link is kept, renewed, let go or forgotten, never as the
    /// account opens or closes. A deliverable from the server's Jamie in the
    /// agent's DM opens on that server as its member, the hop that names it
    /// taken off; one naming another, or no server, opens nothing and asks
    /// no server.
    @Test func aServersLinkIsFollowedAndItsJamiesDeliverableOpensOnIt() async throws {
        let renews = try await Self.strut(token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) })
        let unlinked = try await Self.strut(token: { _ in (403, #"{"error":"not_linked: sphinx:02ab is not linked"}"#) })
        defer { renews.stop(); unlinked.stop() }
        let profile = try profile()
        let base = "http://127.0.0.1:\(renews.port)"
        let now = Date()
        try BoxLink.write([BoxFixture.box(base, renewedAt: now, exp: now.addingTimeInterval(7 * 86_400)),
                           BoxFixture.box("http://127.0.0.1:\(unlinked.port)", renewedAt: now, exp: now.addingTimeInterval(7 * 86_400))], to: profile.boxes)
        let changed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = Boxes()
        boxes.sign = { _ in VisitorSignature(key: "02ab", sig: "1f") }
        boxes.linksChanged = { changed.withLock { $0 += 1 } }
        boxes.open(profile)
        #expect(changed.withLock { $0 } == 0)

        // Both are 127.0.0.1 by their short name: the first linked goes on strut.
        #expect(boxes.peers.map(\.url.absoluteString) == [base])

        let kept = try #require(boxes.links.first)
        let plan = try #require(await boxes.page(on: kept, showing: .file("/peers/127.0.0.1/jobs/j7/files/plan.md"), title: "Plan"))
        #expect(plan.url.absoluteString == base + "/?artifact=%2Fjobs%2Fj7%2Ffiles%2Fplan.md&solo=1")
        #expect(plan.request.value(forHTTPHeaderField: "Authorization") == "Bearer \(kept.token)" && plan.title == "Plan" && boxes.shows(plan))
        let board = try #require(await boxes.page(on: kept, showing: .app("@127.0.0.1/board@v3"), title: "Board"))
        #expect(board.url.absoluteString == base + "/?app=board%40v3&solo=1")
        // A file its Jamie read from another server keeps that hop, for the server's own read-through.
        let report = try #require(await boxes.page(on: kept, showing: .file("/peers/127.0.0.1/peers/lab/jobs/j2/files/report.md"), title: "Report"))
        #expect(report.url.absoluteString == base + "/?artifact=%2Fpeers%2Flab%2Fjobs%2Fj2%2Ffiles%2Freport.md&solo=1")
        let asked = renews.requests.count
        #expect(await boxes.page(on: kept, showing: .file("/peers/acme/jobs/j7/files/plan.md"), title: "Plan") == nil)
        #expect(await boxes.page(on: kept, showing: .file("/jobs/j7/files/plan.md"), title: "Plan") == nil)
        #expect(renews.requests.count == asked && changed.withLock { $0 } == 0)

        // Renewed and let go: told for each; forgotten: told; closed: not.
        await boxes.renewDue(at: now.addingTimeInterval(2 * 86_400))
        #expect(boxes.links.map(\.token) == ["strut-person.renewed"] && changed.withLock { $0 } == 2)
        boxes.forget(try #require(boxes.links.first))
        #expect(changed.withLock { $0 } == 3)
        boxes.close()
        #expect(changed.withLock { $0 } == 3)
    }

    /// Talk to Jamie on a box (docs/box-talk.md): a row for each box whose
    /// Jamie takes calls, in the order they were linked, read once as a
    /// box is linked; none for a box with no voice service, nor for one not
    /// read yet. A box forgotten loses its row.
    @Test func aBoxHasATalkRowOnlyOnceItSaysItsJamieTakesCalls() async throws {
        let renewed: @Sendable (String) -> (Int, String) = { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) }
        let talks: @Sendable (String) -> (Int, String) = { _ in (200, #"{"group":false}"#) }
        let first = try await Self.strut(token: renewed, voice: talks)
        let silent = try await Self.strut(token: renewed, voice: { _ in (503, #"{"error":"voice is not configured"}"#) })
        let linked = try await Self.strut(token: renewed, voice: talks)
        defer { [first, silent, linked].forEach { $0.stop() } }
        let profile = try profile()
        try BoxLink.write([first, silent].map { BoxFixture.box("http://127.0.0.1:\($0.port)", renewedAt: Date(),
                                                                exp: Date().addingTimeInterval(7 * 86_400)) }, to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        #expect(boxes.talkHomes.isEmpty)

        boxes.take(try #require(BoxLinkOffer(box: "http://127.0.0.1:\(linked.port)",
                                             challenge: BoxFixture.challenge(host: "127.0.0.1", exp: BoxFixture.later))))
        await boxes.accept()?.value
        await until { !boxes.talkHomes.isEmpty }
        #expect(boxes.talkHomes.map(\.url.port) == [Int(linked.port)])
        #expect(!first.requests.contains { $0.contains("/voice/calls") })

        await boxes.readCalls()
        #expect(boxes.talkHomes.map(\.url.port) == [Int(first.port), Int(linked.port)])
        #expect(boxes.talkHome(of: boxes.links[1]) == nil)
        #expect(boxes.talkHomes.first?.id == boxes.links[0].home.peer)
        boxes.forget(boxes.links[0])
        #expect(boxes.talkHomes.map(\.url.port) == [Int(linked.port)])
    }

    /// A box's Talk call is asked as its member with the token kept now;
    /// one the box no longer takes (401) is renewed once and the call asked
    /// again with the new token. A box forgotten, or let go because its
    /// member removed the link, is never asked.
    @Test func aBoxsTalkCallIsAskedAsItsMemberAndRenewedOnce() async throws {
        let answer = talkAnswer()
        let stillLinked = OSAllocatedUnfairLock(initialState: true)
        let stub = try await Self.strut(token: { _ in
            stillLinked.withLock { $0 } ? (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) : (403, #"{"error":"not_linked: gone"}"#)
        }, voice: { request in
            request.contains("Bearer strut-person.renewed") ? (200, answer) : (401, #"{"error":"unauthorized"}"#)
        })
        defer { stub.stop() }
        let profile = try profile()
        let kept = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([kept], to: profile.boxes)
        let signed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = boxes(on: profile, signed: signed)
        defer { boxes.close() }
        let home = TalkHome(box: kept, name: kept.title)
        let asked = { stub.requests.filter { $0.hasPrefix("POST /voice/calls ") } }

        let ticket = try await boxes.talk(home, voice: .female)
        #expect(ticket.room == talkRoom && signed.withLock { $0 } == 1)
        #expect(asked().count == 2 && asked().first?.contains("Bearer \(kept.token)") == true)
        #expect(asked().last?.contains("Bearer strut-person.renewed") == true && HTTPStub.jsonBody(of: asked().last ?? "")?["voice"] == "af_heart")
        #expect(boxes.links.first?.token == "strut-person.renewed")

        boxes.forget(try #require(boxes.links.first))
        await #expect(throws: PeelError.self) { try await boxes.talk(home, voice: nil) }
        #expect(asked().count == 2)

        // Its member removed the link there: refused, renewed, let go.
        stillLinked.withLock { $0 = false }
        try BoxLink.write([kept], to: profile.boxes)
        boxes.open(profile)
        await #expect(throws: PeelError.self) { try await boxes.talk(home, voice: nil) }
        #expect(boxes.links.isEmpty && boxes.notice?.contains("removed Peel's link") == true)
        let refused = asked().count
        await #expect(throws: PeelError.self) { try await boxes.talk(home, voice: nil) }
        #expect(asked().count == refused)
    }

    /// A 401 even to a renewed token is said and the box kept: strut's
    /// `/voice/calls` passes on the voice service's own answer, which is 401
    /// when strut's shared secret no longer matches, and the renewal has
    /// just proved the link. Neither the read after linking nor a call lets
    /// the box go.
    @Test func aRouteRefusingARenewedTokenKeepsTheBox() async throws {
        let stub = try await Self.strut(token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) },
                                        voice: { _ in (401, #"{"error":"unauthorized"}"#) })
        defer { stub.stop() }
        let profile = try profile()
        let kept = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([kept], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }

        await boxes.readCalls()
        #expect(boxes.links.count == 1 && boxes.notice == nil && boxes.talkHomes.isEmpty)
        let refused = await #expect(throws: PeelError.self) { try await boxes.talk(TalkHome(box: kept, name: kept.title), voice: nil) }
        #expect(refused?.description == "127.0.0.1 did not accept your sign-in.")
        #expect(boxes.links.map(\.token) == ["strut-person.renewed"] && boxes.notice == nil)
        #expect(try Self.kept(profile) == ["strut-person.renewed"])
    }

    /// A box forgotten while Talk is calling joins no room: its answer,
    /// once it comes, is refused.
    @Test func aBoxForgottenWhileCallingJoinsNoRoom() async throws {
        let answer = talkAnswer()
        let stub = try await Self.strut(token: { _ in (200, BoxFixture.answer(exp: BoxFixture.later)) }, voice: { _ in
            Thread.sleep(forTimeInterval: 0.6)
            return (200, answer)
        })
        defer { stub.stop() }
        let profile = try profile()
        let kept = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([kept], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        let calling = Task { try await boxes.talk(TalkHome(box: kept, name: kept.title), voice: nil) }
        await until { stub.requests.contains { $0.hasPrefix("POST /voice/calls ") } }
        boxes.forget(kept)
        await #expect(throws: PeelError.self) { _ = try await calling.value }
    }

    /// Profile picture sync: linking with sync enabled sends `photoUrl`,
    /// toggling per-server sync on pushes immediately, profile updates push
    /// changes and clears (`null`) with 401 token renewal, 403 drops the box,
    /// 404 (older server) leaves the link intact, and offline failures catch up
    /// on the next sync or open.
    @Test func profilePictureSyncsOnLinkToggleUpdateAndCatchUp() async throws {
        let photoStatus = OSAllocatedUnfairLock(initialState: 200)
        let photoError = OSAllocatedUnfairLock(initialState: "")
        let needsRenewal = OSAllocatedUnfairLock(initialState: false)
        let receivedPhotos = OSAllocatedUnfairLock<[String]>(initialState: [])
        let stub = try await Self.strut(
            token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) },
            photo: { request in
                if needsRenewal.withLock({ $0 }), !request.contains("Bearer strut-person.renewed") {
                    return (401, #"{"error":"unauthorized"}"#)
                }
                let status = photoStatus.withLock { $0 }
                if status == 200 {
                    let body = request.components(separatedBy: "\r\n\r\n").last ?? ""
                    receivedPhotos.withLock { $0.append(body) }
                    return (200, #"{"ok":true,"photoUrl":null}"#)
                }
                let message = photoError.withLock { $0 }
                return (status, #"{"error":"\#(message.isEmpty ? "status \(status)" : message)"}"#)
            }
        )
        defer { stub.stop() }
        let profile = try profile()
        var currentPhoto: String? = "https://memes.example.com/public/v1.jpg"
        let signed = OSAllocatedUnfairLock(initialState: 0)
        let boxes = boxes(on: profile, signed: signed)
        boxes.accountPhotoURL = { currentPhoto }
        defer { boxes.close() }

        // 1. Link with syncPhoto: true sends photoUrl and records syncedPhotoURL.
        let offer = try #require(BoxLinkOffer(box: "http://127.0.0.1:\(stub.port)",
                                              challenge: BoxFixture.challenge(host: "127.0.0.1", exp: BoxFixture.later)))
        boxes.take(offer)
        await boxes.accept(syncPhoto: true)?.value
        let linked = try #require(boxes.links.first)
        #expect(linked.syncPhoto && linked.syncedPhotoURL == currentPhoto)
        let linkReq = try #require(stub.requests.first { $0.hasPrefix("POST /people/link ") })
        #expect(HTTPStub.jsonBody(of: linkReq)?["photoUrl"] == currentPhoto)

        // 2. Profile photo change with 401 renews once and pushes v2.
        needsRenewal.withLock { $0 = true }
        currentPhoto = "https://memes.example.com/public/v2.jpg"
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.first?.token == "strut-person.renewed")
        #expect(boxes.links.first?.syncedPhotoURL == currentPhoto)
        #expect(receivedPhotos.withLock { $0.last?.contains("v2.jpg") == true })

        // 3. Clearing profile photo sends {"photoUrl":null} and clears syncedPhotoURL.
        currentPhoto = nil
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.first?.syncedPhotoURL == nil)
        #expect(receivedPhotos.withLock { $0.last?.contains(#""photoUrl":null"#) == true })

        // 4. Offline failure leaves syncedPhotoURL stale so catch-up retries on next sync.
        photoStatus.withLock { $0 = 503 }
        currentPhoto = "https://memes.example.com/public/v3.jpg"
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.first?.syncedPhotoURL == nil && boxes.problem == nil)

        photoStatus.withLock { $0 = 200 }
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.first?.syncedPhotoURL == currentPhoto)

        // 5. Turning sync off stops pushes; turning it back on pushes immediately.
        boxes.setSyncPhoto(false, for: try #require(boxes.links.first))
        #expect(boxes.links.first?.syncPhoto == false)
        let beforeOff = receivedPhotos.withLock { $0.count }
        currentPhoto = "https://memes.example.com/public/v4.jpg"
        await boxes.syncPhotosIfNeeded().value
        #expect(receivedPhotos.withLock { $0.count } == beforeOff)

        await boxes.setSyncPhoto(true, for: try #require(boxes.links.first))?.value
        #expect(boxes.links.first?.syncPhoto == true && boxes.links.first?.syncedPhotoURL == currentPhoto)
        #expect(receivedPhotos.withLock { $0.count } == beforeOff + 1)

        // 6. Older server (404) is handled gracefully without dropping the link.
        photoStatus.withLock { $0 = 404 }
        currentPhoto = "https://memes.example.com/public/v5.jpg"
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.count == 1 && boxes.notice == nil && boxes.problem == nil)

        // Older server refusing PUT /people/photo with 403 forbidden: also keeps the link.
        photoStatus.withLock { $0 = 403 }
        photoError.withLock { $0 = "forbidden: a peer may read, launch a run" }
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.count == 1 && boxes.notice == nil && boxes.problem == nil)

        // 7. Unlinked server (403 not_linked:) lets the box go.
        photoError.withLock { $0 = "not_linked: sphinx:02ab is no longer linked to ada-3f9a here" }
        await boxes.syncPhotosIfNeeded().value
        #expect(boxes.links.isEmpty && boxes.notice?.contains("removed Peel's link") == true)
    }

    /// Notifications: offered where the box has them, on once the box has this
    /// phone (its token renewed once), told again for another token, off when a
    /// box is forgotten, and never on when the box or the person says no.
    @Test func notificationsAreOnOnceTheServerHasThePhone() async throws {
        let fails = OSAllocatedUnfairLock(initialState: false)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let stub = try await Self.strut(
            token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) },
            apps: { _ in (200, #"{"apps":[{"name":"stadeum/notifications/alerts","title":"Alerts"}]}"#) },
            phone: { request in
                guard request.contains("Bearer strut-person.renewed") else { return (401, #"{"error":"unauthorized"}"#) }
                if request.hasPrefix("POST") { return (202, #"{"runId":"1798747747088"}"#) }
                // Not there yet, then running, then over.
                let read = reads.withLock { $0 += 1; return $0 }
                if read == 1 { return (404, #"{"error":"not found"}"#) }
                if read == 2 { return (200, #"{"status":"running"}"#) }
                return (200, fails.withLock { $0 } ? #"{"status":"error"}"# : #"{"status":"success"}"#)
            }
        )
        defer { stub.stop() }
        let posted = { stub.requests.filter { $0.hasPrefix("POST /workflows/stadeum%2Fnotifications%2Fphone/run ") && $0.contains("renewed") }
            .map { $0.components(separatedBy: "\r\n\r\n").last ?? "" } }
        let profile = try profile()
        let kept = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([kept], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        await boxes.readApps().value
        #expect(!boxes.offersNotify(kept), "a Mac shows none")

        var phone = BoxPhone(token: "aa11", appID: "com.example.peel", sandbox: true)
        var allowed = false
        boxes.phone = { turningOn in
            if turningOn, !allowed { throw PeelError("Off in Settings") }
            return phone
        }
        #expect(boxes.offersNotify(kept) && !boxes.notifies(kept))
        await boxes.setNotify(true, for: kept)?.value
        #expect(boxes.problem?.contains("Off in Settings") == true && !boxes.notifies(boxes.links[0]) && posted().isEmpty)

        allowed = true
        let turning = boxes.setNotify(true, for: kept)
        #expect(boxes.notifies(kept) && boxes.isChangingNotify(kept) && boxes.setNotify(false, for: kept) == nil)
        await turning?.value
        #expect(boxes.links[0].notify && !boxes.isChangingNotify(kept) && boxes.problem == nil)
        #expect(try BoxLink.read(from: profile.boxes).map(\.notify) == [true])
        let body = try #require(posted().first)
        for part in [#""token":"aa11""#, #""on":true"#, #""app":"com.example.peel""#, #""sandbox":true"#] { #expect(body.contains(part), "\(part)") }

        await boxes.registerPhone().value
        #expect(posted().count == 1, "it has this phone")
        phone = BoxPhone(token: "bb22", appID: "com.example.peel", sandbox: true)
        await boxes.registerPhone().value
        #expect(posted().count == 2 && posted()[1].contains("bb22"))

        fails.withLock { $0 = true }
        await boxes.setNotify(false, for: kept)?.value
        #expect(boxes.links[0].notify && boxes.problem?.contains("could not change its notifications") == true)

        fails.withLock { $0 = false }
        boxes.forget(boxes.links[0])
        await until { posted().count == 4 }
        #expect(boxes.links.isEmpty && posted().last?.contains(#""on":false"#) == true)
    }

    /// Notifications turned off while the link is being renewed stay off.
    @Test func aRenewalKeepsTheSwitchAsItIsNow() async throws {
        let stub = try await Self.strut(
            token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) },
            phone: { $0.hasPrefix("POST") ? (202, #"{"runId":"1"}"#) : (200, #"{"status":"success"}"#) }
        )
        defer { stub.stop() }
        let profile = try profile()
        var box = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        box.phone = BoxPhone(token: "aa11", appID: "com.example.peel", sandbox: true)
        try BoxLink.write([box], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        boxes.phone = { _ in BoxPhone(token: "aa11", appID: "com.example.peel", sandbox: true) }
        let off = box
        boxes.sign = { _ in
            await boxes.setNotify(false, for: off)?.value
            return VisitorSignature(key: "02ab", sig: "1f")
        }
        try await boxes.renew(box)
        #expect(boxes.links[0].token == "strut-person.renewed" && !boxes.links[0].notify)
        #expect(try BoxLink.read(from: profile.boxes).map(\.notify) == [false])
    }

    /// Forgetting the account waits for a server no longer than its limit: this one never answers.
    @Test(.timeLimit(.minutes(1))) func theLimitHoldsForATaskThatGoesOn() async {
        let slow = Task { _ = try? await Task.sleep(for: .seconds(3600)) }
        defer { slow.cancel() }
        await BestEffort.run(within: .milliseconds(100)) { await BestEffort.finished(slow) }
        // One that ends is waited for.
        let ended = OSAllocatedUnfairLock(initialState: false)
        let quick = Task {
            try? await Task.sleep(for: .milliseconds(50))
            ended.withLock { $0 = true }
        }
        await BestEffort.finished(quick)
        #expect(ended.withLock { $0 })
    }

    /// What a server may have of this phone is never lost: an answer that didn't come leaves the
    /// switch on, Forget takes off one being turned on, with a new token if the kept one is refused,
    /// a locked Peel's boxes are told too, and one without the package can be turned off.
    @Test func aServerThatMayHaveThePhoneIsToldToForgetIt() async throws {
        let mode = OSAllocatedUnfairLock(initialState: "lost")
        let stub = try await Self.strut(
            token: { _ in (200, BoxFixture.answer(token: "strut-person.renewed", exp: BoxFixture.later)) },
            phone: { request in
                let mode = mode.withLock { $0 }
                if mode == "gone" { return (404, #"{"error":"not found"}"#) }
                if mode == "refused", !request.contains("Bearer strut-person.renewed") { return (401, #"{"error":"unauthorized"}"#) }
                if request.hasPrefix("POST") { return mode == "lost" ? (502, "") : (202, #"{"runId":"1"}"#) }
                return (200, #"{"status":"success"}"#)
            }
        )
        defer { stub.stop() }
        let offs = { stub.requests.filter { $0.hasPrefix("POST /workflows/") && $0.contains(#""on":false"#) } }
        let profile = try profile()
        let box = BoxFixture.box("http://127.0.0.1:\(stub.port)", renewedAt: Date(), exp: Date().addingTimeInterval(7 * 86_400))
        try BoxLink.write([box], to: profile.boxes)
        let boxes = boxes(on: profile, signed: OSAllocatedUnfairLock(initialState: 0))
        defer { boxes.close() }
        var phone: BoxPhone? = BoxPhone(token: "aa11", appID: "com.example.peel", sandbox: true)
        boxes.phone = { _ in phone }

        await boxes.setNotify(true, for: box)?.value
        #expect(boxes.links[0].notify && boxes.problem != nil, "it may have it")

        // Off without Apple's token: the one kept is used.
        phone = nil
        mode.withLock { $0 = "" }
        await boxes.setNotify(false, for: box)?.value
        #expect(!boxes.links[0].notify && offs().count == 1 && offs()[0].contains("aa11"))

        phone = BoxPhone(token: "aa11", appID: "com.example.peel", sandbox: true)
        await boxes.setNotify(true, for: box)?.value
        mode.withLock { $0 = "gone" }
        await boxes.setNotify(false, for: box)?.value
        #expect(!boxes.links[0].notify && boxes.problem == nil)

        // Locked: nothing is open here, but the profile has them.
        mode.withLock { $0 = "" }
        await boxes.setNotify(true, for: box)?.value
        boxes.close()
        var before = offs().count
        await boxes.stopAllNotifications(of: profile).value
        #expect(offs().count == before + 1)

        // Forgotten while it is being turned on, with a token the server no longer takes.
        var plain = box
        plain.phone = nil
        try BoxLink.write([plain], to: profile.boxes)
        boxes.open(profile)
        mode.withLock { $0 = "refused" }
        before = offs().count
        let turning = boxes.setNotify(true, for: box)
        boxes.forget(boxes.links[0])
        await turning?.value
        await until { offs().contains { $0.contains("strut-person.renewed") } }
        #expect(boxes.links.isEmpty && offs().count > before)
    }

    /// A stand-in strut: a renewal's challenge for 127.0.0.1, a link's
    /// answer to `POST /people/link`, `token`'s answer to `POST
    /// /people/token`, `apps`' to `GET /apps`, `places`' to
    /// `/people/places`, `photo`'s to `PUT /people/photo`, `phone`'s to
    /// the workflow a phone is told with, and `voice`'s to
    /// `/voice/calls` and its ticket.
    private static func strut(
        token: @escaping @Sendable (String) -> (Int, String),
        apps: @escaping @Sendable (String) -> (Int, String) = { _ in (200, #"{"apps":[]}"#) },
        places: @escaping @Sendable (String) -> (Int, String) = { _ in (404, #"{"error":"not here"}"#) },
        voice: @escaping @Sendable (String) -> (Int, String) = { _ in (404, #"{"error":"not here"}"#) },
        photo: @escaping @Sendable (String) -> (Int, String) = { _ in (404, #"{"error":"not here"}"#) },
        phone: @escaping @Sendable (String) -> (Int, String) = { _ in (404, #"{"error":"not here"}"#) }
    ) async throws -> HTTPStub {
        try await HTTPStub(respond: { _, request in
            // The request line alone ("\r\n" is one Character, so it is split on as a string).
            let line = request.components(separatedBy: "\r\n").first ?? ""
            if line.contains(" /people/challenge ") || line.contains("/people/challenge HTTP") {
                let challenge = BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, exp: BoxFixture.later)
                return (200, #"{"challenge":"\#(challenge)","exp":1}"#)
            }
            if line.contains("/people/link") { return (200, BoxFixture.answer(exp: BoxFixture.later)) }
            if line.contains("/people/token") { return token(request) }
            if line.contains("/people/places") { return places(request) }
            if line.contains("/people/photo") { return photo(request) }
            if line.contains("/workflows/") { return phone(request) }
            if line.contains("/voice/calls") { return voice(request) }
            if line.contains("/apps") { return apps(request) }
            return (404, #"{"error":"not here"}"#)
        })
    }
}
