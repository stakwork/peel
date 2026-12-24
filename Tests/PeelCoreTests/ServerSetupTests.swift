import CryptoKit
import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Setting a person's own server up (docs/server-setup.md): the line that is
/// pasted in a shell, what a server may ask to have approved, and what one
/// Touch ID signs.
struct ServerSetupTests {
    typealias F = ServerFixture

    // MARK: The line

    /// To the letter, as strut-rs's docs/FORMATS.md has it.
    @Test func theLineIsTheOneTheServerTakes() throws {
        let line = try #require(try F.setup().line)
        let before = "mkdir -p ~/strut-run && cd ~/strut-run && curl -fsSLo server.tar.gz 'https://example.com/files/garden.tar.gz' && echo '"
            + String(repeating: "ab", count: 32) + "  server.tar.gz' | sha256sum -c - && tar -xzf server.tar.gz && ./setup "
        #expect(line.hasPrefix(before))
        let text = String(line.dropFirst(before.count))
        #expect(text.wholeMatch(of: /[A-Za-z0-9_-]+/) != nil)
        var base64 = text.replacing("-", with: "+").replacing("_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        let owner = F.owner.publicKey.rawRepresentation.hex
        #expect(try SignedJSON(#require(Data(base64Encoded: base64))) == RunFixture.json("""
        {"v":1,"server":"garden","endpoint":"garden.example.com:51820","mac":{"name":"my-mac","key":"\(F.mac)"},
         "trust":{"v":1,"org":"peel-\(owner.prefix(8))","seq":1,"prev":"","grants":{"alg":"ed25519","key":"\(owner)"},"changes":{"alg":"ed25519","key":"\(owner)"}}}
        """))
    }

    @Test(arguments: [
        F.file(url: "http://example.com/a.tar.gz"), F.file(url: "https://example.com/a'; rm -rf ~; '"), F.file(url: "https://example.com/$(id)"),
        F.file(url: "https://example.com/a`id`"), F.file(url: "https://example.com/a b"), F.file(url: "https://user@example.com/a"),
        F.file(url: "https://example.com"), F.file(url: "https://example.com/a?b=c"), F.file(url: #"https://example.com/a\nid"#),
        F.file(url: "https://example.com/é"), F.file(sha256: String(repeating: "AB", count: 32)), F.file(sha256: "ab"),
        F.file(sha256: String(repeating: "ab", count: 31) + "'x"), F.file(more: #","run":"id""#),
        F.file(workflows: "[\(F.watch),\(F.watch)]"), F.file(workflows: "[\(F.watch.replacing(#""level":"look""#, with: #""level":"author""#))]"),
        F.file(workflows: "[\(F.watch.replacing(#""name":"watch","#, with: #""name":"watch","version":9,"#))]"),
        // Words that show nothing, a no-break space's too, and one that only looks yet names what it changes.
        F.file(can: #"\u00a0"#), F.file(workflows: "[\(F.water.replacing("Opens the tap", with: " "))]"),
        F.file(workflows: "[\(F.water.replacing("Opens the tap", with: #"\u00a0\u3000"#))]"), F.file(workflows: "[\(F.water.replacing("Water the garden", with: #"\u2003"#))]"),
        F.file(workflows: "[\(F.water.replacing("fix", with: "look"))]"),
        F.file(name: "../read"), F.file(can: #"Can look.\u202e"#), F.file(can: ""),
        F.file().replacing(#""passes":[{"#, with: #""passes":[],"x":[{"#),
    ]) func refusesAFileItCannotTrust(_ text: String) {
        #expect(throws: (any Error).self) { try F.serverFile(text) }
    }

    @Test func readsATypedAddress() {
        for (typed, text) in [("example.com", "example.com:51820"), (" Example.com ", "example.com:51820"), ("203.0.113.5:4000", "203.0.113.5:4000")] {
            #expect(ServerPlace(typed)?.text == text)
        }
        for bad in ["", "example.com:", "example.com:0", "example.com:070", "example.com:70000", "https://example.com", "-example.com", "a..b",
                    "example.com/x", "a b", "a';id", "a$(id)", "[::1]:51820", "éxample.com", "me@example.com"] {
            #expect(ServerPlace(bad) == nil, "\(bad)")
        }
    }

    @Test func takesACodeOnlyForTheAddressTyped() throws {
        var setup = ServerSetup(package: "acme/garden", file: try F.serverFile(), place: try #require(ServerPlace("garden.example.com")),
                                owner: F.owner.publicKey.rawRepresentation, mac: F.mac)
        #expect(throws: ServerProblem.otherAddress("evil.example.com:51820")) { try setup.take(codeFor: "evil.example.com:51820") }
        #expect(setup.stage == .line)
        try setup.take(codeFor: "garden.example.com:51820")
        #expect(setup.stage == .approve)
    }

    // MARK: The app's file

    /// Made by another program, deflated: the digest is over the files themselves.
    @Test func readsAPackageAsZipMadeIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["strut.yaml": Data(repeating: 97, count: 5000), "server.json": Data(F.file().utf8), "apps/B.txt": Data(), "apps/a.txt": Data("é".utf8)]
        for (name, data) in files {
            let file = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", "-r", "app.zip", "strut.yaml", "server.json", "apps"]
        zip.currentDirectoryURL = folder
        try zip.run()
        zip.waitUntilExit()
        let theirs = try Data(contentsOf: folder.appendingPathComponent("app.zip"))
        let tree = ["apps/B.txt", "apps/a.txt", "server.json", "strut.yaml"].map { "\($0)\0\(SHA256.hash(data: files[$0]!).hex)\n" }.joined()
        let digest = "sha256:" + SHA256.hash(data: Data(tree.utf8)).hex
        for data in [theirs, PackageZip.make(files)] {
            let read = try PackageZip(data)
            #expect(read.digest == digest && read.serverFile == files["server.json"])
            #expect(try ServerFile(app: data, digest: digest)?.host == "example.com")
            #expect(throws: ServerProblem.badFile) { try ServerFile(app: data, digest: "sha256:" + String(repeating: "0", count: 64)) }
            #expect(throws: (any Error).self) { try PackageZip(data.dropLast(30)) }
        }
        let none = PackageZip.make(["strut.yaml": Data("a".utf8)])
        #expect(try ServerFile(app: none, digest: PackageZip(none).digest) == nil)
    }

    /// Two files of one name: another reader could take the other one.
    @Test func refusesAFileNamedTwice() throws {
        var zip = PackageZip.make(["server.json": Data("1".utf8), "server.jsoo": Data("2".utf8)])
        while let at = zip.range(of: Data("server.jsoo".utf8)) { zip.replaceSubrange(at, with: Data("server.json".utf8)) }
        #expect(throws: PackageZip.NotAZip.self) { try PackageZip(zip) }
    }

    // MARK: Approving

    private func store(_ setup: ServerSetup) throws -> [String: Data] { ["servers/garden/offers/read.json": try F.offer(for: setup)] }

    private func approve(_ setup: inout ServerSetup, _ objects: inout [String: Data], now: Date = Date(),
                         presence: RunFixture.Presence = .init()) async throws {
        let signing = try await setup.approval(server: "garden", signKey: F.signKey, now: now) { [objects] in objects[$0] }
        let signed = try await signing.sign(with: F.keeper(presence), reason: "")
        setup.keep(signed)
        objects.merge(setup.unsent) { $1 }
        for key in setup.unsent.keys { setup.noteSent(key) }
    }

    private func body(_ objects: [String: Data], _ place: String) throws -> SignedJSON {
        try RunSigned(#require(objects["servers/garden/\(place).json"])).action.body
    }

    /// What the runner will check, on what one Touch ID signed.
    @Test func oneTouchIDSignsWhatTheServerTakes() async throws {
        var setup = try F.setup(F.file(workflows: "[\(F.watch),\(F.water)]"))
        let now = Date(), presence = RunFixture.Presence()
        let signing = try await setup.approval(server: "garden", signKey: F.signKey, now: now) { [store = try store(setup)] in store[$0] }
        #expect(signing.can == ["Can see the beds. Can't water."])
        // What looks goes by its title; what changes something by what its maker says each step does, beside the step itself.
        #expect(signing.actions.map(\.does) == [["Watch the garden"], ["Opens the tap (garden/water)"]])
        #expect(signing.actions.map(\.asksFirst) == [false, true])
        // Each step by its own name below, whatever the words above say.
        #expect(signing.bounds.suffix(2) == ["Watch the garden\ngarden/look\nreport\nEvery 60 seconds", "Water the garden\ngarden/water"])
        #expect(signing.people == [])
        setup.keep(try await signing.sign(with: F.keeper(presence), reason: "look"))
        #expect(presence.reasons == ["look"])
        #expect(setup.stage == .send)
        #expect(Set(setup.unsent.keys) == ["secrets/read", "workflows/watch", "workflows/water"].map { "servers/garden/\($0).json" }.reduce(into: []) { $0.insert($1) })

        let trust = try BaklavaTrust(SignedJSON(setup.trust))
        for (key, data) in setup.unsent {
            let signed = try RunSigned(data), kind: RunSigned.Kind = key.contains("/secrets/") ? .secret : .workflow
            try signed.check(kind, server: "garden", trust: trust, now: now)
            #expect(signed.permission.covers(server: "garden") && signed.permission.allows(.author))
            #expect(abs(signed.expires.timeIntervalSince(now) - 90 * 86_400) < 2)
        }
        // The secret as it was offered, and the app's own workflow.
        #expect(try body(setup.unsent, "secrets/read") == RunFixture.json(F.secret))
        let watch = try #require(body(setup.unsent, "workflows/watch").object)
        #expect(watch["version"] == .int(1) && .object(watch.filter { $0.key != "version" }) == RunFixture.json(F.watch))
    }

    /// A title's fields have no values yet, and a step its maker says nothing of still shows.
    @Test func anActionsWordsNeverShowBraces() async throws {
        func does(_ steps: String) async throws -> [String] {
            let action = #"{"name":"water","yaml":"steps: []\n","manifest":{"level":"fix","steps":[\#(steps)],"secrets":[],"title":"Water {beds} beds ({beds})","input":{"beds":{"type":"int","min":1,"max":9,"label":"Beds"}}}}"#
            let setup = try F.setup(F.file(workflows: "[\(action)]"))
            let signing = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { [store = try store(setup)] in store[$0] }
            #expect(signing.actions.allSatisfy(\.asksFirst) && !signing.bounds.joined().contains("{"))
            return signing.actions.flatMap(\.does)
        }
        #expect(try await does(#""log""#) == ["Water … beds (…)"])
        #expect(try await does(#""garden/water","log""#) == ["garden/water"])
    }

    /// Only what runs by itself does without asking: a look that has no hours of its own waits for a yes too.
    @Test func aLookThatDoesNotRunByItselfAsksFirst() async throws {
        let setup = try F.setup(F.file(workflows: "[\(F.watch.replacing(#""every":60,"#, with: ""))]"))
        let signing = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { [store = try store(setup)] in store[$0] }
        #expect(signing.actions.map(\.asksFirst) == [true] && signing.actions.first?.does == ["Watch the garden"])
    }

    /// What an update left out goes on under what was approved before: said each time, until that ends.
    @Test func whatAnUpdateLeavesOutIsStillSaid() async throws {
        var setup = try F.setup(F.file(workflows: "[\(F.watch),\(F.water)]")), objects = try store(setup)
        let start = Date()
        func left(_ setup: ServerSetup, at now: Date = start) async throws -> [ServerSigning.Left] {
            try await setup.approval(server: "garden", signKey: F.signKey, now: now) { [objects] in objects[$0] }.left
        }
        #expect(try await left(setup) == [])
        try await approve(&setup, &objects, now: start)
        let ends = try #require(setup.ends)
        setup.update(to: try F.serverFile(F.file(workflows: "[\(F.water)]")))
        let watch = [ServerSigning.Left(does: ["Watch the garden"], until: ends)]
        #expect(try await left(setup) == watch)

        // Approved, kept, and people changed since: the next update still says it, and one more.
        try await approve(&setup, &objects, now: start.addingTimeInterval(1))
        try await change(&setup, &objects, to: setup.adding(Data(repeating: 1, count: 32).base64EncodedString(), name: "Ana"))
        setup = try JSONDecoder().decode(ServerSetup.self, from: JSONEncoder().encode(setup))
        setup.update(to: try F.serverFile(F.file(workflows: "[]")))
        #expect(try await left(setup).map(\.does) == [["Watch the garden"], ["Opens the tap (garden/water)"]])
        #expect(try await left(setup, at: ends).map(\.does) == [["Opens the tap (garden/water)"]])
        // Back in the app, it is approved like the rest.
        setup.update(to: try F.serverFile(F.file(workflows: "[\(F.watch),\(F.water)]")))
        #expect(try await left(setup) == [])
        // Another server never had it.
        setup.update(to: try F.serverFile(F.file(workflows: "[]")))
        let other = try F.offer(for: setup, signer: RunFixture.key(22))
        let signing = try await setup.approval(server: "garden", signKey: RunFixture.key(22).publicKey.rawRepresentation.hex, now: start) { $0.contains("/offers/") ? other : nil }
        #expect(signing.left == [])
    }

    /// A record kept by a Peel from before that reads as it did.
    @Test func anOlderRecordStillReads() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
        var approved = try #require(json["approved"] as? [String: Any])
        #expect(approved.removeValue(forKey: "dropped") != nil)
        json["approved"] = approved
        let old = try JSONDecoder().decode(ServerSetup.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.stage == .done && old.people == setup.people && old.ends == setup.ends)
    }

    @Test func aCancelledTouchIDSignsNothing() async throws {
        let setup = try F.setup(), presence = RunFixture.Presence()
        presence.present = false
        let signing = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { [store = try store(setup)] in store[$0] }
        await #expect(throws: RunProblem.notConfirmed) { _ = try await signing.sign(with: F.keeper(presence), reason: "") }
    }

    /// Whatever a server that means harm offers, nothing of it is approved.
    @Test func refusesWhatIsNotTheAppsOrNotTheServers() async throws {
        let setup = try F.setup()
        let cases: [(String, Data?, ServerProblem)] = [
            ("nothing yet", nil, .notReady),
            ("another key's", try F.offer(for: setup, signer: RunFixture.stranger), .notTrusted),
            ("another server's", try F.offer(for: setup, server: "other"), .notTrusted),
            ("another kind", try F.offer(for: setup, kind: "report"), .notTrusted),
            ("not JSON", Data("{".utf8), .notTrusted),
            ("someone else's", try F.offer(for: setup, trust: String(repeating: "0", count: 64)), .otherOwner),
            ("more than it may", try F.offer(for: setup, limits: #"[["rate=10"]]"#), .otherThanTheApp),
            ("another order of limits", try F.offer(for: setup, limits: #"[["rate=10"],["only=look"]]"#), .otherThanTheApp),
            ("another step", try F.offer(for: setup, secret: F.secret.replacing("garden/look", with: "garden/water")), .otherThanTheApp),
            ("another name", try F.offer(for: setup, secret: F.secret.replacing(#""name":"read""#, with: #""name":"all""#)), .otherThanTheApp),
            ("a field too many", try F.offer(for: setup, secret: F.secret.replacing("{\"name\"", with: "{\"also\":1,\"name\"")), .notTrusted),
        ]
        for (what, offer, problem) in cases {
            await #expect(throws: problem, "\(what)") {
                _ = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { _ in offer }
            }
        }
        await #expect(throws: ServerProblem.noAnswer(ServerPlace("garden.example.com")!)) {
            _ = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { _ throws(RunProblem) in throw .storeFailed(nil) }
        }
    }

    // MARK: Versions

    @Test func raisesAVersionOnlyForSomethingElse() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        try await approve(&setup, &objects)
        #expect(try body(objects, "workflows/watch").object?["version"] == .int(1))

        let changed = try F.serverFile(F.file(workflows: "[\(F.watch.replacing("steps: []", with: "steps: [ ]"))]"))
        setup.update(to: changed)
        #expect(setup.stage == .approve)
        try await approve(&setup, &objects)
        #expect(try body(objects, "workflows/watch").object?["version"] == .int(2))
        #expect(setup.stage == .done)
        // The server lost it, or shows an older one: what is kept here counts.
        objects["servers/garden/workflows/watch.json"] = nil
        setup.update(to: try F.serverFile())
        try await approve(&setup, &objects)
        #expect(try body(objects, "workflows/watch").object?["version"] == .int(3))
    }

    /// Anyone with the code can put a workflow there, with the highest version there is.
    @Test func countsNothingFromAVersionThatIsNotOurs() async throws {
        var setup = try F.setup(), objects = try store(setup)
        let theirs = RunFixture(date: Date()).signed(RunFixture.json(F.watch.replacing(#""name":"watch","#, with: #""name":"watch","version":9007199254740991,"#)), server: "garden", servers: ["garden"])
        objects["servers/garden/workflows/watch.json"] = theirs
        try await approve(&setup, &objects)
        let version = try #require(body(objects, "workflows/watch").object?["version"]?.int)
        #expect(abs(version - Int64(Date().timeIntervalSince1970)) < 60)
        objects["servers/garden/workflows/watch.json"] = theirs
        try await approve(&setup, &objects)
        #expect(try body(objects, "workflows/watch").object?["version"] == .int(version))
    }

    /// Another app file for the server itself: the line has to be pasted again.
    @Test func asksForTheLineAgainOnlyWhenTheServerChanges() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        for text in [F.file(sha256: String(repeating: "cd", count: 32)), F.file(limits: "[]"), F.file(url: "https://example.org/x")] {
            var next = setup
            next.update(to: try F.serverFile(text))
            #expect(next.stage == .line)
        }
        setup.update(to: try F.serverFile())
        #expect(setup.stage == .done)
    }

    // MARK: People and renewing

    private func change(_ setup: inout ServerSetup, _ objects: inout [String: Data], to people: [ServerPerson], now: Date = Date()) async throws {
        let signing = try await setup.approval(of: people, now: now) { [objects] in objects[$0] }
        setup.keep(try await signing.sign(with: F.keeper(), reason: ""))
        objects.merge(setup.unsent) { $1 }
        for key in setup.unsent.keys { setup.noteSent(key) }
    }

    @Test func signsTheWholeListEachTime() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        let (ana, ben) = (Data(repeating: 1, count: 32).base64EncodedString(), Data(repeating: 2, count: 32).base64EncodedString())
        try await change(&setup, &objects, to: setup.adding("\(ana):\(String(repeating: "ab", count: 32))", name: "Ana María"))
        try await change(&setup, &objects, to: setup.adding(" \(ben)\n", name: "Ben"))
        #expect(try body(objects, "macs") == RunFixture.json(#"{"version":2,"macs":[{"name":"ana-maria","key":"\#(ana)","host":100},{"name":"ben","key":"\#(ben)","host":101}]}"#))
        #expect(setup.people.map(\.address) == ["10.77.0.100", "10.77.0.101"])

        #expect(throws: ServerProblem.keyTaken) { try setup.adding(ana, name: "Other") }
        #expect(throws: ServerProblem.keyTaken) { try setup.adding(F.mac, name: "Me") }
        #expect(throws: ServerProblem.nameTaken) { try setup.adding(Data(repeating: 3, count: 32).base64EncodedString(), name: "BEN") }
        #expect(throws: ServerProblem.badName) { try setup.adding(Data(repeating: 3, count: 32).base64EncodedString(), name: " - ") }
        // This Mac's own name there, however it is typed: taking them off by it would put this Mac out.
        for own in ["My Mac", "my-mac", " MY_MAC! ", "My Mac 2", "my-mac-14"] {
            #expect(throws: ServerProblem.ownName, "\(own)") { try setup.adding(Data(repeating: 3, count: 32).base64EncodedString(), name: own) }
        }
        #expect(try setup.adding(Data(repeating: 3, count: 32).base64EncodedString(), name: "My MacBook").last?.name == "my-macbook")
        for bad in ["", "ana", String(ana.dropLast()), "a b \(ana)", Data(count: 32).base64EncodedString(), ana + "="] {
            #expect(throws: ServerProblem.badKey, "\(bad)") { try setup.adding(bad, name: "New") }
        }

        // Out again: the list without them, and their number is free.
        try await change(&setup, &objects, to: setup.people.filter { $0.name != "ana-maria" })
        #expect(try body(objects, "macs").object?["version"] == .int(3))
        #expect(setup.people.map(\.name) == ["ben"])
        #expect(try setup.adding(ana, name: "Ana").last?.host == 100)
        // The rest is still there, under the same permission.
        #expect(Set(setup.approved?.bodies.keys ?? [:].keys) == ["macs", "secrets/read", "workflows/watch"])
    }

    /// Renew works past the end too, and changes nothing but how long it lasts.
    @Test func renewsTheSameForAsLong() async throws {
        let start = Date().addingTimeInterval(-100 * 86_400)
        var setup = try F.setup(), objects = try store(setup)
        // Signed on a day long ago: put together without reading it back today.
        let old = try await setup.approval(server: "garden", signKey: F.signKey, now: start) { [objects] in objects[$0] }
        await #expect(throws: (any Error).self) { _ = try await old.sign(with: F.keeper(), reason: "") }
        setup.keep(old.next, unsent: [:])
        #expect(setup.needsRenewal() && setup.hasEnded())
        await #expect(throws: ServerProblem.ended) { _ = try await setup.approval(of: [], now: Date()) { _ in nil } }

        let signing = try await setup.renewal(now: Date()) { [objects] in objects[$0] }
        setup.keep(try await signing.sign(with: F.keeper(), reason: ""))
        objects.merge(setup.unsent) { $1 }
        #expect(!setup.needsRenewal())
        #expect(setup.needsRenewal(at: Date().addingTimeInterval(77 * 86_400)))
        #expect(!setup.needsRenewal(at: Date().addingTimeInterval(75 * 86_400)))
        #expect(try body(objects, "workflows/watch").object?["version"] == .int(1))
        #expect(try body(objects, "secrets/read") == RunFixture.json(F.secret))
    }

    /// Past the end no new list can be signed, but the server may still let them in:
    /// said with what to do there, until the server has the list Renew signs.
    @Test func whoIsTakenOffAfterTheEndIsNotOutYet() async throws {
        let start = Date().addingTimeInterval(-100 * 86_400)
        var setup = try F.setup(), objects = try store(setup)
        setup.keep(try await setup.approval(server: "garden", signKey: F.signKey, now: start) { [objects] in objects[$0] }.next, unsent: [:])
        let people = try setup.adding(Data(repeating: 1, count: 32).base64EncodedString(), name: "Ana")
        setup.keep(try await setup.approval(of: people, now: start) { [objects] in objects[$0] }.next, unsent: [:])
        try setup.drop(try #require(setup.people.first))
        #expect(setup.people == [] && setup.notOutYet.map(\.name) == ["ana"])
        #expect(setup.outBy() <= Date() && setup.notOutYet.first?.command.contains(Data(repeating: 1, count: 32).base64EncodedString()) == true)
        // A clock that was ahead, and is right again: still nothing to wait for.
        #expect(setup.outBy(at: start) <= start)

        let signing = try await setup.renewal(now: Date()) { [objects] in objects[$0] }
        setup.keep(try await signing.sign(with: F.keeper(), reason: ""))
        #expect(setup.notOutYet.map(\.name) == ["ana"])
        setup.noteList(1, at: Date())
        #expect(setup.notOutYet.map(\.name) == ["ana"])
        setup.noteList(2, at: Date())
        #expect(setup.notOutYet == [])
    }

    /// Two with one name, one after the other, and one let in as "my-mac" by a Peel that still allowed it: each goes by their own key.
    @Test func theRemovalCommandNamesNobody() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        let keys = [1, 2, 3].map { Data(repeating: $0, count: 32).base64EncodedString() }
        for (name, key) in zip(["ana", "ana", "my-mac"], keys) {
            try await change(&setup, &objects, to: [ServerPerson(name: name, key: key, host: 100)])
        }
        try await change(&setup, &objects, to: [])
        #expect(setup.notOutYet.map(\.name) == ["ana", "ana", "my-mac"])
        for (leaving, key) in zip(setup.notOutYet, keys) {
            #expect(leaving.command.contains(key) && !leaving.command.contains(leaving.name) && !keys.contains { $0 != key && leaving.command.contains($0) })
        }
    }

    /// Read back damaged: what is no key, or is this Mac's own, never gets into a command.
    @Test func aDamagedKeyNeverGetsIntoTheCommand() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        let key = Data(repeating: 1, count: 32).base64EncodedString()
        try await change(&setup, &objects, to: setup.adding(key, name: "Ana"))
        try await change(&setup, &objects, to: [])
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
        var leaving = try #require(json["leaving"] as? [String: String])
        #expect(leaving == [key: "ana"])
        for bad in ["", "'; touch /tmp/x; '", key + " ", String(key.dropLast()), F.mac] { leaving[bad] = "bad" }
        json["leaving"] = leaving
        let read = try JSONDecoder().decode(ServerSetup.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(read.notOutYet == setup.notOutYet && read.notOutYet.map(\.id) == [key])
    }

    /// The server takes no version below the highest it saw, whatever its store still shows.
    @Test func aWorkflowThatComesBackGoesOnFromItsVersion() async throws {
        let both = F.file(workflows: "[\(F.watch),\(F.water)]"), changed = F.file(workflows: "[\(F.watch.replacing("60", with: "90")),\(F.water)]")
        var setup = try F.setup(both), objects = try store(setup)
        try await approve(&setup, &objects)
        setup.update(to: try F.serverFile(changed))
        try await approve(&setup, &objects)
        setup.update(to: try F.serverFile(F.file(workflows: "[\(F.water)]")))
        try await approve(&setup, &objects)
        objects = try store(setup)
        setup.update(to: try F.serverFile(both))
        try await approve(&setup, &objects)
        #expect(try body(objects, "workflows/watch").object?["version"] == .int(3))
    }

    /// Approved by a Peel that still took words that show nothing, and a look that says what it changes.
    @Test func whatWasApprovedBeforeTheStricterRulesCanStillBeLookedAfter() async throws {
        let title = F.watch.replacing("Watch the garden", with: " "), look = F.water.replacing("fix", with: "look")
        let old = F.file(workflows: "[\(title),\(look)]", can: " ")
        #expect(throws: (any Error).self) { try F.serverFile(old) }
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        func asOld(_ setup: ServerSetup) throws -> ServerSetup {
            let file = SignedJSON.object(try #require(try SignedJSON(Data(old.utf8)).object)).canonical
            var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
            var approved = try #require(json["approved"] as? [String: Any]), bodies = try #require(approved["bodies"] as? [String: String])
            for (name, text) in [("watch", title), ("water", look)] {
                bodies["workflows/\(name)"] = SignedJSON.object(try #require(try SignedJSON(Data(text.utf8)).object).merging(["version": .int(1)]) { $1 }).canonical.base64EncodedString()
            }
            (approved["bodies"], approved["file"], json["file"]) = (bodies, file.base64EncodedString(), file.base64EncodedString())
            json["approved"] = approved
            return try JSONDecoder().decode(ServerSetup.self, from: JSONSerialization.data(withJSONObject: json))
        }
        setup = try asOld(setup)
        try await change(&setup, &objects, to: setup.adding(Data(repeating: 1, count: 32).base64EncodedString(), name: "Ana"))
        try await change(&setup, &objects, to: [])
        let renewal = try await setup.renewal(now: Date()) { [objects] in objects[$0] }
        setup.keep(try await renewal.sign(with: F.keeper(), reason: ""))
        setup.update(to: try F.serverFile(F.file(workflows: "[]")))
        let left = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { [objects] in objects[$0] }.left
        #expect(left.map(\.does) == [["watch"], ["Water the garden"]])
    }

    /// Words the server signed before someone was taken off, shown again by the
    /// program between: no proof. A clock a little behind, or one that was wrong
    /// and is not any more, holds nothing up for good.
    @Test func onlyWordsFromAfterTheRemovalCount() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        try await change(&setup, &objects, to: setup.adding(Data(repeating: 1, count: 32).base64EncodedString(), name: "Ana"))
        try await change(&setup, &objects, to: [])
        let now = Date()
        func out(_ at: Date?, now: Date = now) -> Bool {
            var next = setup
            next.noteList(9, at: at, now: now)
            return next.notOutYet.isEmpty
        }
        #expect(!out(now.addingTimeInterval(-3600)) && !out(nil))
        #expect(out(now) && out(now.addingTimeInterval(-240)) && out(now.addingTimeInterval(7200)))
        // The server is half an hour behind: its next words, an hour later, count.
        #expect(!out(now.addingTimeInterval(-1800)) && out(now.addingTimeInterval(1800), now: now.addingTimeInterval(3600)))
        // This Mac was a day ahead then.
        let before = now.addingTimeInterval(-86_400)
        #expect(out(before, now: before))
    }

    /// Quit in the middle: what was approved is sent later as it is.
    @Test func keepsWhatWasSignedUntilTheServerHasIt() async throws {
        var setup = try F.setup()
        let signing = try await setup.approval(server: "garden", signKey: F.signKey, now: Date()) { [store = try store(setup)] in store[$0] }
        setup.keep(try await signing.sign(with: F.keeper(), reason: ""))
        let item = RunFixture.Item()
        try setup.write(to: item)
        var again = try #require(try ServerSetup.read(item))
        #expect(again == setup && again.stage == .send)
        for key in again.unsent.keys { again.noteSent(key) }
        #expect(again.stage == .done)
        again.waitingApp = "ab"
        #expect(again.stage == .app)
    }

    /// The key another Mac shows: only the tunnel's half goes on the list.
    @Test func aPersonsKeyIsReadInBothForms() {
        let key = Data(repeating: 9, count: 32).base64EncodedString(), other = String(repeating: "ab", count: 32)
        for good in [key, key + ":" + other, " \(key):\n\(other)\n"] { #expect(ServerPerson.read(good) == key, "\(good)") }
        for bad in ["", ":", other, key + ":", key + ":" + other + ":", key + ":" + other.dropLast(), other + ":" + key, "ana " + key] {
            #expect(ServerPerson.read(bad) == nil, "\(bad)")
        }
    }

    /// The screen that approves a server's requests takes this one as a store, for the owner's key alone.
    @Test func itsStoreIsHeldByTheOwnersKey() async throws {
        var setup = try F.setup(), objects = try store(setup)
        try await approve(&setup, &objects)
        #expect(try F.setup().store(through: nil).runPermission == nil)
        let store = setup.store(through: RunStore.Door(port: 4100, token: "t"))
        let permission = try #require(store.runPermission)
        try store.check(permission, key: F.owner.publicKey.rawRepresentation, now: Date())
        #expect(throws: RunProblem.permissionForOtherKey) { try store.check(permission, key: RunFixture.mine.publicKey.rawRepresentation, now: Date()) }
    }
}
