import CryptoKit
import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore
@testable import PeelTestSupport

/// Setting a server up step by step, against a stand-in for the server at the
/// tunnel's port: each step kept, nothing approved without the person, and
/// strut told nothing before.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct ServerOwnerTests {
    typealias F = ServerFixture

    private let kept = RunFixture.Item(), item = RunFixture.Item(), key = RunFixture.Item()
    private let presence = RunFixture.Presence()
    private let appFile = FileManager.default.temporaryDirectory.appendingPathComponent("server-app-\(UUID().uuidString).zip")
    private let zip = PackageZip.make(["strut.yaml": Data("a".utf8), "server.json": Data(ServerFixture.file().utf8)])

    private func owner() -> ServerOwner {
        ServerOwner(kept: kept, item: item, keeper: FileApprovalKey(file: key, checker: presence), appFile: appFile)
    }

    private func app(_ zip: Data) throws -> AppPackage {
        try #require(AppPackage(.object(["package": .string("acme/garden"), "version": .string("1"), "digest": .string(PackageZip(zip).digest)]), installed: []))
    }

    private static func code(place: String = "garden.example.com:51820", key: String = F.signKey, approval: String? = nil) throws -> String {
        var wire: [String: Any] = ["url": "http://10.77.0.1:8080", "token": "store-secret", "server": "garden", "key": key,
                                   "tunnel": ["address": "10.77.0.2", "peer": F.mac, "endpoint": place]]
        wire["approval"] = approval
        return "srun1_" + (try JSONSerialization.data(withJSONObject: wire)).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    private func start(_ owner: ServerOwner) throws {
        let app = try app(zip)
        let file = try #require(try ServerOwner.serverFile(in: zip, app)), place = try #require(ServerPlace("garden.example.com"))
        try owner.start(app, zip, sets: file, at: place)
    }

    /// Up to where there is something to approve.
    private func offered(_ server: RunStoreStub) async throws -> (ServerOwner, ServerCode) {
        let owner = owner()
        try start(owner)
        try owner.take(code: Self.code())
        let code = try #require(try ServerCode(Self.code())), setup = try #require(owner.setup)
        let offer = try F.offer(for: setup)
        server.objects.withLock { $0["servers/garden/offers/read.json"] = offer }
        owner.opened(code, port: Int(server.stub.port))
        #expect(await owner.connected())
        return (owner, code)
    }

    @Test func goesOnWherePeelWasQuit() async throws {
        let server = try await RunStoreStub()
        let first = owner()
        try start(first)
        let line = try #require(first.setup?.line)
        #expect(line.contains("./setup "))

        let second = owner()
        #expect(second.setup?.stage == .line && second.setup?.line == line)
        #expect(throws: ServerProblem.otherAddress("evil.example.com:51820")) { try second.take(code: Self.code(place: "evil.example.com:51820")) }
        // What may be approved is this Mac's to say, never the server's.
        #expect(throws: ServerProblem.notItsCode) { try second.take(code: Self.code(approval: "{}")) }
        #expect(try KeptServer.existing(in: kept)?.code == nil)
        try second.take(code: Self.code())

        let third = owner(), code = try #require(try ServerCode(Self.code()))
        #expect(third.setup?.stage == .approve && !third.allows(code))
        third.opened(code, port: Int(server.stub.port))
        // Nothing there yet: asked again later, and said meanwhile.
        #expect(await !third.connected())
        #expect(third.problem == ServerProblem.notReady.description && third.review == nil)
        let offer = try F.offer(for: try #require(third.setup))
        server.objects.withLock { $0["servers/garden/offers/read.json"] = offer }
        #expect(await third.connected())
        #expect(third.review?.can == ["Can see the beds. Can't water."] && third.problem == nil && !third.allows(code))

        // The server goes away between Touch ID and the last of it.
        server.down.withLock { $0 = true }
        #expect(await !third.approve())
        #expect(presence.reasons.count == 1 && third.setup?.stage == .send)
        server.down.withLock { $0 = false }

        let fourth = owner()
        fourth.opened(code, port: Int(server.stub.port))
        #expect(await fourth.connected())
        #expect(presence.reasons.count == 1 && fourth.setup?.stage == .app && fourth.allows(code))
        #expect(server.objects.withLock { $0.keys.sorted() } == ["servers/garden/offers/read.json", "servers/garden/secrets/read.json", "servers/garden/workflows/watch.json"])
        #expect(try fourth.waitingApp() == zip)
        try fourth.addedApp()
        #expect(owner().setup?.stage == .done && !FileManager.default.fileExists(atPath: appFile.path))
    }

    @Test func aCancelledTouchIDLeavesItToApprove() async throws {
        let server = try await RunStoreStub()
        let (owner, code) = try await offered(server)
        defer { try? owner.forget() }
        presence.present = false
        #expect(await !owner.approve())
        #expect(owner.problem == "Not approved." && owner.review != nil && !owner.allows(code))
        #expect(server.objects.withLock { $0.count } == 1)
        presence.present = true
        #expect(await owner.approve())
        #expect(owner.allows(code))
        // The same name with another key is another server.
        let other = try #require(try ServerCode(Self.code(key: String(repeating: "ab", count: 32))))
        #expect(!owner.allows(other))
    }

    /// Locked while Touch ID was asking: nothing of it is kept or sent.
    @Test func whatWasSignedAfterClosingGoesNowhere() async throws {
        let server = try await RunStoreStub()
        let (owner, _) = try await offered(server)
        presence.waiting = { await MainActor.run { owner.close() } }
        #expect(await !owner.approve())
        #expect(server.objects.withLock { $0.count } == 1)
        #expect(self.owner().setup?.stage == .approve)
        try owner.forget()
    }

    @Test func letsAnotherMacInAndOutAgain() async throws {
        let server = try await RunStoreStub()
        let (owner, code) = try await offered(server)
        #expect(await owner.approve())
        let theirs = Data(repeating: 9, count: 32).base64EncodedString()
        #expect(await owner.add(person: theirs + ":" + String(repeating: "ab", count: 32), name: "Ana"))
        let ana = try #require(owner.setup?.people.first)
        let given = try #require(owner.code(for: ana).flatMap(ServerCode.init))
        #expect(given.address == "10.77.0.100" && given.door == code.door && given.token == code.token && given.peer == code.peer)
        #expect(given.server == code.server && given.place == code.place && given.signKey == code.signKey)
        #expect(await owner.remove(ana))
        #expect(owner.setup?.people == [] && presence.reasons.count == 3)
        let list = try RunSigned(try #require(server.objects.withLock { $0["servers/garden/macs.json"] })).action.body
        #expect(list == RunFixture.json(#"{"version":2,"macs":[]}"#))

        // Out only once the server itself says it has that list.
        func says(_ info: Data) async -> Bool {
            server.objects.withLock { $0["servers/garden/info.json"] = info }
            return await owner.connected()
        }
        #expect(await !owner.connected())
        #expect(await !says(try F.info(macs: 1)))
        #expect(await !says(try F.info(macs: 2, signer: RunFixture.key(22))))
        #expect(self.owner().setup?.notOutYet.map(\.name) == ["ana"])
        // Not waited for longer than that: then the person does it there.
        let wait = try #require(self.owner().setup?.outBy().timeIntervalSinceNow)
        #expect(wait > 60 && wait <= 120)
        #expect(self.owner().setup?.notOutYet.first?.command.hasPrefix("cd ~/strut-run && docker compose exec door sh -c '") == true)
        #expect(try await says( F.info(macs: 2)))
        #expect(self.owner().setup?.notOutYet == [])
        // It has gone past ours: the next is above it.
        _ = await says(try F.info(macs: 9))
        #expect(await owner.add(person: theirs, name: "Ana"))
        let next = try RunSigned(try #require(server.objects.withLock { $0["servers/garden/macs.json"] })).action.body
        #expect(next.object?["version"]?.int == 10)
        // Only from the Mac that set it up.
        try owner.forget()
        #expect(await !owner.add(person: theirs, name: "Ana"))
        #expect(owner.problem == ServerProblem.notASetup.description && key.data == nil && item.data == nil)
    }

    /// The line pasted again, on the same server or on one built anew: what
    /// is there is approved again, and nothing of the old one goes to the new.
    @Test func aNewCodeIsApprovedAgain() async throws {
        let server = try await RunStoreStub()
        let (owner, code) = try await offered(server)
        #expect(await owner.approve())
        try owner.addedApp()
        let theirs = Data(repeating: 9, count: 32).base64EncodedString()
        #expect(await owner.add(person: theirs, name: "Ana"))

        try owner.showLine()
        #expect(try owner.cancel() && owner.setup?.stage == .done)
        try owner.showLine()
        // The server lost all it had.
        server.objects.withLock { $0 = $0.filter { $0.key.contains("/offers/") } }
        try owner.take(code: Self.code())
        #expect(owner.setup?.stage == .approve && owner.allows(code))
        #expect(try !owner.cancel())
        #expect(await owner.connected())
        // Those let in before are let in again, and are on the screen.
        #expect(owner.review?.people == ["ana"])
        #expect(await owner.approve())
        #expect(server.objects.withLock { $0.keys.sorted() } == ["servers/garden/macs.json", "servers/garden/offers/read.json", "servers/garden/secrets/read.json", "servers/garden/workflows/watch.json"])

        // Another server under the same name. A removal the old one never got stays here.
        // Away between Touch ID and the sending.
        presence.waiting = { server.down.withLock { $0 = true } }
        #expect(await !owner.remove(try #require(owner.setup?.people.first)))
        presence.waiting = {}
        #expect(owner.setup?.hasUnsent == true)
        server.down.withLock { $0 = false }
        let anew = RunFixture.key(22), key = anew.publicKey.rawRepresentation.hex
        let offer = try F.offer(for: try #require(owner.setup), signer: anew)
        server.objects.withLock { $0 = ["servers/garden/offers/read.json": offer] }
        try owner.showLine()
        try owner.take(code: Self.code(key: key))
        let other = try #require(try ServerCode(Self.code(key: key)))
        owner.opened(other, port: Int(server.stub.port))
        #expect(!owner.allows(other))
        #expect(await owner.connected())
        #expect(server.objects.withLock { $0.count } == 1)
        #expect(await owner.approve())
        #expect(owner.allows(other) && owner.setup?.people == [] && owner.setup?.notOutYet == [])
        #expect(server.objects.withLock { $0["servers/garden/macs.json"] } == nil)
        try owner.forget()
    }

    /// Quit after Touch ID, then an update begun: who was taken out is out
    /// all the same.
    @Test func aRemovalGoesFirst() async throws {
        let server = try await RunStoreStub()
        let (owner, _) = try await offered(server)
        #expect(await owner.approve())
        try owner.addedApp()
        #expect(await owner.add(person: Data(repeating: 9, count: 32).base64EncodedString(), name: "Ana"))
        // Away between Touch ID and the sending.
        presence.waiting = { server.down.withLock { $0 = true } }
        #expect(await !owner.remove(try #require(owner.setup?.people.first)))
        presence.waiting = {}
        server.down.withLock { $0 = false }
        try owner.showLine()
        _ = await owner.connected()
        let list = try RunSigned(try #require(server.objects.withLock { $0["servers/garden/macs.json"] })).action.body
        #expect(list == RunFixture.json(#"{"version":2,"macs":[]}"#))
        try owner.forget()
    }

    /// Picked while the first one was still going in: the end of that one is not the end of this.
    @Test func anUpdatePickedMeanwhileStillWaits() async throws {
        let server = try await RunStoreStub()
        let (owner, _) = try await offered(server)
        defer { try? owner.forget() }
        #expect(await owner.approve())
        let first = try owner.waitingApp()
        let next = PackageZip.make(["strut.yaml": Data("b".utf8), "server.json": Data(F.file(workflows: "[\(F.watch),\(F.water)]").utf8)])
        let app = try app(next)
        try owner.update(app, next, sets: try #require(try ServerOwner.serverFile(in: next, app)))
        try owner.addedApp(first)
        #expect(await owner.connected())
        #expect(await owner.approve())
        #expect(owner.setup?.stage == .app)
        #expect(try owner.waitingApp() == next)
        try owner.addedApp(next)
        #expect(owner.setup?.stage == .done)
    }

    /// Another server's code pasted while the first one's offer was being read: that offer is not shown.
    @Test func anOfferOfTheServerBeforeIsNotShown() async throws {
        let owner = owner()
        try start(owner)
        defer { try? owner.forget() }
        try owner.take(code: Self.code())
        let offer = try F.offer(for: try #require(owner.setup))
        let (asked, answer) = (AsyncStream<Void>.makeStream(), DispatchSemaphore(value: 0))
        let slow = try await HTTPStub { _, request in
            guard request.contains("/offers/") else { return (404, "") }
            asked.continuation.yield()
            answer.wait()
            return (200, String(decoding: offer, as: UTF8.self))
        }
        defer { slow.stop() }
        owner.opened(try #require(try ServerCode(Self.code())), port: Int(slow.port))
        async let read = owner.connected()
        for await _ in asked.stream { break }
        let other = try Self.code(key: String(repeating: "ab", count: 32))
        try owner.showLine()
        try owner.take(code: other)
        owner.opened(try #require(ServerCode(other)), port: Int(slow.port))
        answer.signal()
        _ = await read
        #expect(owner.review == nil && owner.setup?.stage == .approve)
    }

    /// What the command does on the server, by a shell here: its key stays out, also of who was let in
    /// there by hand, and nobody else does. Twice is the same as once.
    @Test func theCommandCutsOffOneKeyAlone() async throws {
        let server = try await RunStoreStub()
        let (owner, _) = try await offered(server)
        defer { try? owner.forget() }
        #expect(await owner.approve())
        try owner.addedApp()
        let key = Data(repeating: 1, count: 32).base64EncodedString(), other = Data(repeating: 2, count: 32).base64EncodedString()
        #expect(await owner.add(person: key, name: "Ana"))
        #expect(await owner.remove(try #require(owner.setup?.people.first)))
        let command = try #require(owner.setup?.notOutYet.first?.command)
        #expect(!command.contains("\n") && !command.contains("ana"))

        let folder = FileManager.default.temporaryDirectory.appending(path: "peel-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let macs = folder.appending(path: "macs"), out = folder.appending(path: "out"), wg = folder.appending(path: "wg")
        try Data("#!/bin/sh\necho \"$@\" >>\(folder.path)/asked\n".utf8).write(to: wg)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wg.path)
        let inner = try #require(command.split(separator: "'").last).replacing("/tunnel/", with: folder.path + "/")
        func run(stops: Bool = false) throws {
            let shell = Process()
            shell.executableURL = URL(filePath: "/bin/sh")
            shell.arguments = ["-c", String(inner)]
            shell.environment = ["PATH": folder.path + ":/usr/bin:/bin"]
            try shell.run()
            shell.waitUntilExit()
            #expect((shell.terminationStatus != 0) == stops)
        }
        // By hand under another name; and "ana" there is someone else.
        let mine = "my-mac \(F.mac) 2\nana \(other) 3\n"
        try Data((mine + "old \(key) 4\n").utf8).write(to: macs)
        for _ in 0..<2 {
            try run()
            #expect(try String(contentsOf: macs, encoding: .utf8) == mine)
            #expect(Set(try String(contentsOf: out, encoding: .utf8).split(separator: "\n").map(String.init)) == [key])
        }
        #expect(try String(contentsOf: folder.appending(path: "asked"), encoding: .utf8) == String(repeating: "set wg0 peer \(key) remove\n", count: 2))
        // Nobody else there: grep finds nothing to keep.
        try Data("old \(key) 4\n".utf8).write(to: macs)
        try run()
        #expect(try Data(contentsOf: macs).isEmpty)
        // The new list could not be written: the old one stays.
        try Data((mine + "old \(key) 4\n").utf8).write(to: macs)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "macs.new"), withDestinationURL: URL(filePath: "/dev/null"))
        try run()
        #expect(try String(contentsOf: macs, encoding: .utf8).hasPrefix(mine))
        try FileManager.default.removeItem(at: folder.appending(path: "macs.new"))
        // The list can't be read, or is gone: it stops, and nothing is changed. An empty list would keep the owner out.
        let asked = folder.appending(path: "asked"), before = try [Data(contentsOf: macs), Data(contentsOf: out), Data(contentsOf: asked)]
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: macs.path)
        try run(stops: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: macs.path)
        #expect(try [Data(contentsOf: macs), Data(contentsOf: out), Data(contentsOf: asked)] == before)
        try FileManager.default.removeItem(at: macs)
        try run(stops: true)
        #expect(!FileManager.default.fileExists(atPath: macs.path) && !FileManager.default.fileExists(atPath: folder.appending(path: "macs.new").path))
        #expect(try [Data(contentsOf: out), Data(contentsOf: asked)] == Array(before.dropFirst()))
    }

    /// The panel was closed while Peel asked strut, so its file was gone: nothing begins with another file than the one read.
    @Test func anUpdateNeverBeginsWithoutItsFile() async throws {
        let server = try await RunStoreStub()
        let (owner, _) = try await offered(server)
        defer { try? owner.forget() }
        #expect(await owner.approve())
        try owner.addedApp()
        let next = PackageZip.make(["strut.yaml": Data("b".utf8), "server.json": Data(F.file(workflows: "[\(F.watch),\(F.water)]").utf8)])
        let app = try app(next), up = try #require(try ServerOwner.serverFile(in: next, app))
        for file in [Data(), zip] { #expect(throws: ServerProblem.badFile) { try owner.update(app, file, sets: up) } }
        #expect(owner.setup?.stage == .done && self.owner().setup?.stage == .done)
    }

    /// The Keychain was locked as Peel started: the rest of a removal waits, is said, and
    /// neither shows as a setup nor is written over.
    @Test func aRemovalThatCannotBeFinishedYetIsNoSetup() async throws {
        let server = try await RunStoreStub()
        let (first, _) = try await offered(server)
        #expect(await first.approve())
        try kept.delete()
        let stuck = Stuck(item)
        func again() -> ServerOwner { ServerOwner(kept: kept, item: stuck, keeper: FileApprovalKey(file: key, checker: presence), appFile: appFile) }
        let owner = again()
        #expect(owner.setup == nil && owner.problem != nil)
        #expect(throws: PeelError.self) { try start(owner) }
        #expect(item.data != nil && self.kept.data == nil)
        stuck.locked = false
        #expect(again().problem == nil && item.data == nil)
        try start(again())
        try self.owner().forget()
    }

    private final class Stuck: SecretItem, @unchecked Sendable {
        let item: RunFixture.Item
        var locked = true
        init(_ item: RunFixture.Item) { self.item = item }
        func read() throws -> Data? { try item.read() }
        func write(_ data: Data) throws { try item.write(data) }
        func delete() throws {
            if locked { throw PeelError("Locked.") }
            try item.delete()
        }
    }

    /// Peel ended between forgetting the code and the rest: what is left goes, or no server could be set up again.
    @Test func aRemovalCutShortIsFinished() async throws {
        let server = try await RunStoreStub()
        let (owner, _) = try await offered(server)
        #expect(await owner.approve())
        #expect(self.owner().setup != nil)
        try kept.delete()
        #expect(self.owner().setup == nil && item.data == nil && key.data == nil)
        // One whose code is yet to come stays.
        try start(self.owner())
        #expect(self.owner().setup?.stage == .line)
        try self.owner().forget()
    }

    @Test func anUpdateCanBeLeft() async throws {
        let server = try await RunStoreStub()
        let (owner, code) = try await offered(server)
        #expect(await owner.approve())
        try owner.addedApp()
        let next = PackageZip.make(["strut.yaml": Data("b".utf8), "server.json": Data(F.file(sha256: String(repeating: "cd", count: 32)).utf8)])
        let app = try app(next)
        let file = try #require(try ServerOwner.serverFile(in: next, app))
        try owner.update(app, next, sets: file)
        #expect(owner.setup?.stage == .line && owner.allows(code))
        // Picked once more, it is still not approved.
        #expect(owner.hasNews(app, file))
        #expect(try owner.cancel())
        #expect(owner.setup?.stage == .done && !FileManager.default.fileExists(atPath: appFile.path))
        try owner.forget()
    }
}
