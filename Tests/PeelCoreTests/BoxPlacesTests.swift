import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Jamie from a box (docs/jamie-tribes.md; strut's specs/API.md §13.4 and
/// §13.6, "Places"): strut's three place routes as the person, on a
/// stand-in, and a tribe's Jamie row put together from the linked boxes
/// (`JamieChoices`): what it offers, what it shows picked, what a pick adds
/// and removes, its one-tap suggestion, and which members of the tribe are
/// another Jamie.
struct BoxPlacesTests {
    static let tribe = String(repeating: "ab", count: 33)
    static let boxJamie = String(repeating: "0c", count: 33)
    static let hiveJamie = String(repeating: "0d", count: 33)

    /// A stand-in strut answering `respond` under the mount path `/lab`, and the box kept for it.
    private static func box(_ respond: @escaping @Sendable (String) -> (Int, String)) async throws -> (HTTPStub, BoxLink) {
        let stub = try await HTTPStub(respond: { _, request in respond(request) })
        return (stub, BoxFixture.box("http://127.0.0.1:\(stub.port)/lab"))
    }

    // MARK: strut's routes, on a stand-in

    /// Reading asks as the person (their token the bearer, under the box's
    /// mount path) and takes the Sphinx host's account as the box's Jamie,
    /// lower case, and the person's sphinx places by tribe key; anything
    /// else in the list is left out. A strut from before places (404) has
    /// no Jamie; a token it no longer takes (401) is `TokenRefused`.
    @Test func readingPlacesTakesTheBoxsJamieAndThePersonsTribes() async throws {
        let answer = #"{"hosts":[{"host":"slack","account":"slack:T1"},{"host":"sphinx","account":"sphinx:\#(Self.boxJamie.uppercased())"}],"#
            + #""places":[{"host":"sphinx","key":"\#(Self.tribe.uppercased())","link":"l","account":"sphinx:02","at":1},"#
            + #"{"host":"slack","key":"\#(String(repeating: "cd", count: 33))","link":"l","account":"x","at":1},"#
            + #"{"host":"sphinx","key":"not a tribe","link":"l","account":"x","at":1}]}"#
        let (stub, box) = try await Self.box { request in
            if request.contains("Bearer strut-person.gone") { return (401, #"{"error":"unauthorized"}"#) }
            return request.hasPrefix("GET /lab/people/places ") ? (200, answer) : (404, #"{"error":"not found"}"#)
        }
        defer { stub.stop() }
        let places = try await BoxClient(box: box.url).places(box)
        #expect(places == BoxPlaces(jamie: Self.boxJamie, tribes: [Self.tribe]))
        #expect(try #require(stub.requests.first).contains("Authorization: Bearer \(box.token)"))

        let (older, olderBox) = try await Self.box { _ in (404, #"{"error":"not found"}"#) }
        defer { older.stop() }
        // Not the box's own word: it offers no Jamie, and says nothing of where one of its own may be.
        #expect(try await BoxClient(box: olderBox.url).places(olderBox) == BoxPlaces(jamie: nil, tribes: [], answered: false))

        var gone = box
        gone.token = "strut-person.gone"
        await #expect(throws: BoxClient.TokenRefused.self) { _ = try await BoxClient(box: box.url).places(gone) }
    }

    /// Adding posts the sphinx host, the tribe's key in lower case, its link
    /// and its name as one line, and answers the box's Jamie; an answer
    /// about another tribe, or naming no Sphinx key, is not taken.
    @Test func addingAPlacePostsTheTribeAndAnswersTheBoxsJamie() async throws {
        let (stub, box) = try await Self.box { request in
            let key = HTTPStub.jsonBody(of: request)?["key"] ?? ""
            let account = key == Self.tribe ? "sphinx:\(Self.boxJamie)" : "sphinx:nope"
            return (200, #"{"place":{"host":"sphinx","key":"\#(key)","link":"l","account":"sphinx:02ab","at":1},"account":"\#(account)"}"#)
        }
        defer { stub.stop() }
        let jamie = try await BoxClient(box: box.url).addPlace(box, tribe: Self.tribe.uppercased(), link: "sphinx.chat://?action=tribeV2", name: "Build\ners")
        #expect(jamie == Self.boxJamie)
        let request = try #require(stub.requests.first)
        #expect(request.hasPrefix("POST /lab/people/places ") && request.contains("Authorization: Bearer \(box.token)"))
        #expect(HTTPStub.jsonBody(of: request) == ["host": "sphinx", "key": Self.tribe, "link": "sphinx.chat://?action=tribeV2", "name": "Build ers"])

        let error = await #expect(throws: PeelError.self) {
            _ = try await BoxClient(box: box.url).addPlace(box, tribe: String(repeating: "cd", count: 33), link: "l", name: nil)
        }
        #expect(error?.description.contains("could not be read") == true)
    }

    /// strut's refusals of a place, in words the person can act on: another
    /// person's link, a box with no Sphinx host ready, a busy box; the rest
    /// in strut's own words.
    @Test(arguments: [
        (409, #"{"error":"place_linked: sphinx:ab is linked by another person here — they remove it first"}"#, "Someone else on 127.0.0.1 already added Jamie"),
        (404, #"{"error":"no_host: no sphinx host is ready here"}"#, "127.0.0.1 isn't ready for tribes yet"),
        (429, #"{"error":"slow down"}"#, "busy"),
        (400, #"{"error":"name is one line of at most 80 characters"}"#, "127.0.0.1 said: name is one line"),
        (404, #"{"error":"not found"}"#, "127.0.0.1 said: not found"),
    ])
    func aRefusedPlaceIsSaidPlainly(status: Int, body: String, words: String) async throws {
        let (stub, box) = try await Self.box { _ in (status, body) }
        defer { stub.stop() }
        let error = await #expect(throws: PeelError.self) {
            _ = try await BoxClient(box: box.url).addPlace(box, tribe: Self.tribe, link: "l", name: nil)
        }
        #expect(error?.description.contains(words) == true, "\(error?.description ?? "")")
    }

    /// Removing deletes the person's place by the host and the tribe's key;
    /// one that was not theirs (`removed: false`) is gone as far as they go.
    @Test func removingAPlaceDeletesItByKey() async throws {
        let (stub, box) = try await Self.box { request in
            request.hasPrefix("DELETE /lab/people/places/sphinx/\(Self.tribe) ") ? (200, #"{"removed":false}"#) : (500, #"{"error":"boom"}"#)
        }
        defer { stub.stop() }
        try await BoxClient(box: box.url).removePlace(box, tribe: Self.tribe.uppercased())
        #expect(try #require(stub.requests.first).contains("Authorization: Bearer \(box.token)"))
        await #expect(throws: PeelError.self) { try await BoxClient(box: box.url).removePlace(box, tribe: String(repeating: "cd", count: 33)) }
    }

    // MARK: The row's choices

    private static let lab = BoxFixture.box("https://lab.example.com")
    private static let shop = BoxFixture.box("https://shop.example.com/jamie")

    /// The pick waits for every box, except one whose read failed. Then it is
    /// the one that has Jamie in the tribe, or none; a tribe in two is said as both.
    @Test func thePickWaitsForEverySourceThenSaysWhereJamieIs() throws {
        let ready = BoxPlaces(jamie: Self.boxJamie, tribes: [])
        let holding = BoxPlaces(jamie: Self.boxJamie, tribes: [Self.tribe])
        #expect(JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: ready]).pick(of: Self.tribe) == nil)
        #expect(JamieChoices().pick(of: Self.tribe) == .noJamie)

        let onShop = JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: ready, Self.shop.url: holding])
        #expect(onShop.pick(of: Self.tribe) == JamieSource(Self.shop))
        #expect(onShop.jamie(of: JamieSource(Self.shop)) == Self.boxJamie)
        #expect(onShop.pick(of: String(repeating: "cd", count: 33)) == .noJamie)

        let both = JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: holding, Self.shop.url: holding])
        #expect(both.linked(Self.tribe) == [JamieSource(Self.lab), JamieSource(Self.shop)])

        // A box whose read failed holds up nothing.
        let down = JamieChoices(boxes: [Self.lab], failed: [Self.lab.url])
        #expect(down.pick(of: Self.tribe) == .noJamie && down.options(for: Self.tribe).map(\.id) == [""])
        #expect(!down.offersBoxes(in: Self.tribe))
    }

    /// The row offers each box with a Jamie ready by its name (one without
    /// only when it has the tribe; two of one name by their hosts, and on one
    /// host by their paths too), then No Jamie.
    @Test func theRowOffersBoxesThenNoJamie() throws {
        let unready = BoxFixture.box("https://old.example.com")
        let choices = JamieChoices(boxes: [Self.lab, unready, Self.shop], places: [
            Self.lab.url: BoxPlaces(jamie: Self.boxJamie, tribes: []),
            unready.url: BoxPlaces(jamie: nil, tribes: []),
            Self.shop.url: BoxPlaces(jamie: nil, tribes: [Self.tribe]),
        ])
        let options = choices.options(for: Self.tribe)
        #expect(options.map(\.name) == ["lab", "shop", "No Jamie"])
        #expect(options.map { JamieSource(id: $0.id) } == [JamieSource(Self.lab), JamieSource(Self.shop), .noJamie])
        #expect(JamieSource(id: JamieSource(Self.shop).id) == .box("https://shop.example.com/jamie"))
        #expect(!AgentArtifact.Handle.isPeerID(JamieSource(Self.lab).id))
        #expect(JamieChoices(boxes: [unready], places: [unready.url: BoxPlaces(jamie: nil, tribes: [])])
            .options(for: Self.tribe).map(\.id) == [""])
        let a = BoxFixture.box("https://lab.example.com/a"), b = BoxFixture.box("https://lab.example.com/b")
        let ready = BoxPlaces(jamie: Self.boxJamie, tribes: [])
        #expect(JamieChoices(boxes: [a, b, Self.shop], places: [a.url: ready, b.url: ready, Self.shop.url: ready])
            .options(for: Self.tribe).map(\.name) == ["lab.example.com/a", "lab.example.com/b", "shop", "No Jamie"])
        // Two servers of one name on different hosts: each by its host.
        let mine = BoxFixture.box("https://strut.stadeum.example.com"), theirs = BoxFixture.box("https://strut.stadeum.example.org")
        #expect(JamieChoices(boxes: [mine, theirs], places: [mine.url: ready, theirs.url: ready])
            .options(for: Self.tribe).map(\.name) == ["strut.stadeum.example.com", "strut.stadeum.example.org", "No Jamie"])
    }

    /// A pick adds the new source first, then removes every other that has
    /// Jamie in the tribe. No Jamie removes them all. Nothing to do when the
    /// pick is all there is, and nothing at all before every source has said.
    @Test func aPickAddsTheNewSourceThenRemovesTheOthers() throws {
        let holding = BoxPlaces(jamie: Self.boxJamie, tribes: [Self.tribe])
        let shop = JamieSource(Self.shop), lab = JamieSource(Self.lab)

        let onShop = JamieChoices(boxes: [Self.lab, Self.shop],
                                  places: [Self.lab.url: BoxPlaces(jamie: Self.boxJamie, tribes: []), Self.shop.url: holding])
        #expect(onShop.plan(lab, in: Self.tribe)! == (add: lab, remove: [shop]))
        #expect(onShop.plan(shop, in: Self.tribe)! == (add: nil, remove: []))
        #expect(onShop.plan(.noJamie, in: Self.tribe)! == (add: nil, remove: [shop]))

        let both = JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: holding, Self.shop.url: holding])
        #expect(both.plan(shop, in: Self.tribe)! == (add: nil, remove: [lab]))
        #expect(both.plan(.noJamie, in: Self.tribe)! == (add: nil, remove: [lab, shop]))
        #expect(JamieChoices(boxes: [Self.lab], places: [:]).plan(lab, in: Self.tribe) == nil)
    }

    /// With no Jamie yet, the one tap is a box with a Jamie ready at the
    /// host one of the tribe's pages is on. Never once the tribe has a Jamie,
    /// nor a box with no Jamie ready.
    @Test func aBoxIsSuggestedOnlyWhereTheTribesPagesAre() throws {
        var tribe = Tribe(pubkey: Self.tribe, host: "h", isOwner: true)
        tribe.appURL = "https://LAB.example.com/apps/board"
        let ready = BoxPlaces(jamie: Self.boxJamie, tribes: [])
        let holding = BoxPlaces(jamie: Self.boxJamie, tribes: [Self.tribe])
        let choices = JamieChoices(boxes: [Self.shop, Self.lab], places: [Self.shop.url: ready, Self.lab.url: ready])
        #expect(choices.suggestion(for: tribe) == .init(id: JamieSource(Self.lab).id, name: "lab"))

        #expect(JamieChoices(boxes: [Self.lab], places: [Self.lab.url: BoxPlaces(jamie: nil, tribes: [])])
            .suggestion(for: tribe) == nil)
        #expect(JamieChoices(boxes: [Self.lab], places: [Self.lab.url: holding]).suggestion(for: tribe) == nil)
    }

    // MARK: One Jamie (docs/jamie-tribes.md)

    private static let owner = String(repeating: "0a", count: 33)
    private static let person = String(repeating: "0e", count: 33)

    private static func member(_ key: String, _ alias: String, marked: Bool = false, pending: Bool = false) -> TribeMember {
        TribeMember(alias: alias, photoURL: nil, pubkey: key, pending: pending, seesSenders: marked)
    }

    private static func list(_ members: TribeMember..., complete: Bool = true) -> TribeMembers {
        TribeMembers(members: [member(owner, "Owner")] + members, complete: complete)
    }

    /// Another Jamie in a tribe is a member that carries the owner's mark
    /// to know who is speaking, or one the tribe lists under the name of
    /// the Jamie the person has there, whichever of the two the tribes
    /// server renamed `_2`. Each row: the list beside the person's Jamie
    /// (`boxJamie`), and whose keys come back. A person is never one,
    /// whatever their name, unless it is Jamie's own: then the row lists
    /// them, and its owner decides.
    @Test(arguments: [
        // A Jamie whose leave never reached the tribe holds the plain name. Peel takes the mark off one
        // it takes out, so this is the case found live: told only by the name the two share.
        ([member(boxJamie, "Jamie_2", marked: true), member(hiveJamie, "Jamie")], [hiveJamie]),
        // One never taken out (its server no longer linked here) still carries the mark.
        ([member(boxJamie, "Jamie_2", marked: true), member(hiveJamie, "Jamie", marked: true)], [hiveJamie]),
        // The same before the box's Jamie posted: both still read "Jamie".
        ([member(boxJamie, "Jamie", marked: true), member(hiveJamie, "Jamie", marked: true)], [hiveJamie]),
        // An unmarked one under Jamie's name, from someone else's server or a tribes server that marks no one.
        ([member(boxJamie, "Jamie"), member(hiveJamie, "Jamie_2")], [hiveJamie]),
        // A marked one whatever it is called.
        ([member(boxJamie, "Jamie", marked: true), member(hiveJamie, "Assistant", marked: true)], [hiveJamie]),
        // People, and the person's own Jamie alone.
        ([member(boxJamie, "Jamie", marked: true), member(person, "Jamie Lee"), member(hiveJamie, "Kate_2")], []),
        // One waiting to join is the owner's to answer in Members.
        ([member(boxJamie, "Jamie", marked: true), member(hiveJamie, "Jamie", marked: true, pending: true)], []),
        // The person's Jamie not listed yet: only the mark tells.
        ([member(person, "Jamie"), member(hiveJamie, "Jamie", marked: true)], [hiveJamie]),
    ] as [([TribeMember], [String])])
    func anotherJamieIsAMarkedMemberOrOneUnderJamiesName(members: [TribeMember], others: [String]) {
        let list = TribeMembers(members: [Self.member(Self.owner, "Owner")] + members, complete: true)
        #expect(list.otherJamies(besides: [Self.boxJamie.uppercased()], owner: Self.owner).map(\.pubkey) == others)
    }

    /// Never the owner, even marked or named like Jamie; none from the
    /// people seen posting (anyone else's list), which names no keys; and a
    /// name of two characters is not a renamed one.
    @Test func theOwnerAndAnIncompleteListNameNoOtherJamie() {
        let owned = TribeMembers(members: [Self.member(Self.owner, "Jamie", marked: true), Self.member(Self.boxJamie, "Jamie_2")], complete: true)
        #expect(owned.otherJamies(besides: [Self.boxJamie], owner: Self.owner.uppercased()).isEmpty)
        let seen = Self.list(Self.member(Self.hiveJamie, "Jamie", marked: true), complete: false)
        #expect(seen.otherJamies(besides: [], owner: Self.owner).isEmpty)
        #expect(TribeMembers.plainAlias("_2") == "_2" && TribeMembers.plainAlias("Jamie_2") == "Jamie" && TribeMembers.plainAlias("Jamie_22") == "Jamie_22")
    }

    /// A tribe's row names another Jamie only once every linked box has
    /// itself said which tribes it has: a box not read yet, whose read
    /// failed, or with no places to ask may be where that Jamie is from,
    /// and its Remove would take out the person's own. With no box linked, or none that has the tribe, one the
    /// owner marked earlier is still said: Hive's, after Peel stopped
    /// connecting to it. A box that has the tribe keeps its own Jamie.
    @Test func otherJamiesWaitForEveryLinkedBox() {
        let shopJamie = Self.hiveJamie
        let members = Self.list(Self.member(Self.boxJamie, "Jamie", marked: true), Self.member(shopJamie, "Jamie_2", marked: true))
        func others(_ choices: JamieChoices) -> [String?] {
            choices.otherJamies(in: Self.tribe.uppercased(), members: members, owner: Self.owner).map(\.pubkey)
        }
        let onLab = BoxPlaces(jamie: Self.boxJamie, tribes: [Self.tribe])
        // No box linked: both were marked by this owner, and neither is theirs now.
        #expect(others(JamieChoices()) == [Self.boxJamie, shopJamie])
        // lab has the tribe: its Jamie is the person's, the other one is not.
        #expect(others(JamieChoices(boxes: [Self.lab], places: [Self.lab.url: onLab])) == [shopJamie])
        // shop is linked too and has the tribe: both are the person's (the row says to pick one).
        let onShop = BoxPlaces(jamie: shopJamie, tribes: [Self.tribe])
        #expect(others(JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: onLab, Self.shop.url: onShop])).isEmpty)
        // shop linked and not read yet, or its read failed: nothing is said.
        #expect(others(JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: onLab])).isEmpty)
        #expect(others(JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: onLab], failed: [Self.shop.url])).isEmpty)
        // lab has the tribe and does not say its Jamie's key (its Sphinx host is not ready): its Jamie may be either.
        let unready = BoxPlaces(jamie: nil, tribes: [Self.tribe])
        #expect(others(JamieChoices(boxes: [Self.lab], places: [Self.lab.url: unready])).isEmpty)
        // shop has no places to ask (a 404, which a proxy answers too): one of these may be its own.
        let silent = BoxPlaces(jamie: nil, tribes: [], answered: false)
        #expect(others(JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: onLab, Self.shop.url: silent])).isEmpty)
        // shop answered that it has no Jamie and no such tribe: lab's stays the person's, the other is not.
        let none = BoxPlaces(jamie: nil, tribes: [])
        #expect(others(JamieChoices(boxes: [Self.lab, Self.shop], places: [Self.lab.url: onLab, Self.shop.url: none])) == [shopJamie])
        // No list read yet.
        #expect(JamieChoices().otherJamies(in: Self.tribe, members: nil, owner: Self.owner).isEmpty)
    }
}
