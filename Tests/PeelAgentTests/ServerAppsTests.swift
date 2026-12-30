import AgentKit
import Foundation
import os
import Testing
@testable import PeelAgent
import PeelCore
@testable import PeelTestSupport

/// A linked Stadeum server's app on this Mac: what Peel asks its strut for.
struct ServerAppsTests {
    private static func app(_ package: String = "acme/film") throws -> AppPackage {
        let read = #"{"package":"\#(package)","version":"1.0.0","digest":"sha256:01","items":[{"kind":"app","name":"creator"}],"requires":{}}"#
        return try #require(AppPackage(try AgentKit.JSONValue(parsing: read), installed: []))
    }

    /// strut's answers: `followed` its subscriptions, `sync` a read of one,
    /// `packages` what is installed, `peers` the servers it has, `publish`
    /// what publishing an app would do, or did.
    private func strut(followed: String = "", sync: String = #"{"status":"applied"}"#, packages: String = "[]", peers: String = "", publish: String = "{}") async throws -> (AutomationsClient, HTTPStub) {
        let stub = try await HTTPStub { _, request in
            let line = request.components(separatedBy: "\r\n").first ?? ""
            if line.hasPrefix("POST"), line.contains("/sync ") { return (200, sync) }
            if line.contains("/publish") { return (200, publish) }
            if line.hasPrefix("GET /packages/subscriptions ") { return (200, "{\"subscriptions\":[\(followed)]}") }
            if line.hasPrefix("GET /packages ") || line.hasPrefix("GET /packages?light=1 ") { return (200, "{\"packages\":\(packages)}") }
            if line.hasPrefix("GET /peers ") { return (200, "{\"peers\":[\(peers)]}") }
            if line.hasPrefix("GET /apps/acme%2Ffilm%2Fcreator ") { return (200, #"{"manifest":{"data":{"shared":true}}}"#) }
            if line.hasPrefix("GET /apps ") {
                return (200, #"{"apps":[{"name":"acme/film/creator","activeVersion":"v1"},{"name":"acme/shop/till"},{"name":"notes"}]}"#)
            }
            return (200, "{}")
        }
        let base = try #require(URL(string: "http://127.0.0.1:\(stub.port)"))
        return (AutomationsClient(server: try #require(MemoryServer(base: base, key: "k"))), stub)
    }

    private func asked(_ stub: HTTPStub) -> [String] {
        stub.requests.compactMap { $0.components(separatedBy: " HTTP/1.1").first }.filter { !$0.hasPrefix("GET") }
    }

    /// Its package's latest there is followed, and waited for.
    @Test func itIsFollowedFromItsServer() async throws {
        let (client, stub) = try await strut()
        defer { stub.stop() }
        try await client.addApp(Self.app(), from: "films")
        #expect(asked(stub) == ["PUT /packages/subscriptions/films.acme.film", "POST /packages/subscriptions/films.acme.film/sync"])
        let put = try #require(stub.requests.first { $0.hasPrefix("PUT") })
        let body = try #require(HTTPStub.jsonBody(of: put))
        #expect(body["peer"] == "films" && body["package"] == "acme/film" && body["channel"] == "main")
    }

    /// One already followed keeps its id; a new one's is never another's, nor longer than strut takes.
    @Test func itsIdIsItsOwn() async throws {
        let (again, first) = try await strut(followed: #"{"id":"mine","peer":"films","package":"acme/film"}"#)
        defer { first.stop() }
        try await again.addApp(Self.app(), from: "films")
        #expect(asked(first).first == "PUT /packages/subscriptions/mine")

        let long = "acme/" + String(repeating: "a", count: 80)
        for (package, followed) in [("acme/film", #"{"id":"films.acme.film","peer":"films","package":"acme/other"}"#), (long, "")] {
            let (client, stub) = try await strut(followed: followed)
            defer { stub.stop() }
            try await client.addApp(Self.app(package), from: "films")
            let id = try #require(asked(stub).first?.components(separatedBy: "/").last)
            #expect(id.hasPrefix("films.acme.") && id != "films.acme.film" && id.count <= 64, "\(id)")
        }
    }

    /// One strut could not add is said in words, and nothing of it stays.
    @Test(arguments: [
        (#"{"status":"waiting","waiting":{"secrets":["FILM_KEY"]}}"#, "FILM_KEY"),
        (#"{"status":"held","held":[{"package":"acme/film","by":"x"}]}"#, "already have film"),
        (#"{"status":"error","error":"no such step"}"#, "no such step"),
    ])
    func oneNotAddedLeavesNothing(_ sync: String, _ says: String) async throws {
        let (client, stub) = try await strut(sync: sync)
        defer { stub.stop() }
        let error = await #expect(throws: PeelError.self) { try await client.addApp(Self.app(), from: "films") }
        #expect(error?.description.contains(says) == true, "\(error?.description ?? "")")
        #expect(asked(stub).last == "DELETE /packages/subscriptions/films.acme.film?uninstall=1")

        // One followed before still is.
        let (again, kept) = try await strut(followed: #"{"id":"mine","peer":"films","package":"acme/film"}"#, sync: sync)
        defer { kept.stop() }
        await #expect(throws: PeelError.self) { try await again.addApp(Self.app(), from: "films") }
        #expect(asked(kept).last == "POST /packages/subscriptions/mine/sync")
    }

    /// Removed with the package; not while it was changed here, nor one from anywhere else.
    @Test func itIsRemovedUnlessChangedHere() async throws {
        func remove(_ fields: String) async throws -> (String?, [String]) {
            let (client, stub) = try await strut(packages: #"[{"package":"acme/other"},{"package":"acme/film"\#(fields)}]"#)
            defer { stub.stop() }
            do { try await client.removeApp("acme/film") } catch { return ("\(error)", asked(stub)) }
            return (nil, asked(stub))
        }
        let team = #","team":{"peer":"films","subscription":"s1"}"#
        let gone = try await remove(team + #","changes":[]"#)
        #expect(gone.0 == nil && gone.1 == ["DELETE /packages/subscriptions/s1?uninstall=1"])
        let changed = try await remove(team + #","changes":[{"kind":"app","name":"acme/film/creator","change":"edited"}]"#)
        #expect(changed.0?.contains("changed") == true && changed.1.isEmpty)
        let own = try await remove("")
        #expect(own.0 != nil && own.1.isEmpty)
    }

    /// Each of the person's own apps says the server it was added from, and
    /// whether it keeps its data there.
    @Test func anAppSaysWhereItCameFrom() async throws {
        let (client, stub) = try await strut(packages: #"[{"package":"acme/film","home":{"peer":"films"}},{"package":"acme/shop","home":{"peer":"shops"}}]"#)
        defer { stub.stop() }
        let apps = try await client.ownApps()
        #expect(apps.map(\.home) == ["films", "shops", nil] && apps.map(\.shared) == [true, false, false])
        #expect(apps.map(\.isInstalled) == [true, true, false])
        // From a store: installed, and no server's.
        let (other, second) = try await strut(packages: #"[{"package":"acme/shop"}]"#)
        defer { second.stop() }
        let shop = try await other.ownApps().first { $0.package == "acme/shop" }
        #expect(shop?.isInstalled == true && shop?.home == nil)
    }

    /// What publishing would do is read as strut says it, a refusal in the server's words.
    @Test func whatPublishingWouldDo() async throws {
        func plan(_ answer: String) async throws -> AppPublishPlan {
            let (client, stub) = try await strut(publish: answer)
            defer { stub.stop() }
            let plan = try await client.publishPlan(of: "acme/film/creator", to: "films")
            #expect(stub.requests.first?.hasPrefix("GET /apps/acme%2Ffilm%2Fcreator/publish?to=films ") == true)
            return plan
        }
        let new = try await plan(#"{"state":"new","lands":"live","another":true,"startsEmpty":true}"#)
        #expect(new.state == .new && new.isLive && new.isAnother && new.startsEmpty && new.refusal == nil)
        let changed = try await plan(#"{"state":"changed","lands":"review","changes":[],"refused":{"code":"release_push_off","message":"films takes no apps"}}"#)
        #expect(changed.state == .changed && !changed.isLive && !changed.isAnother && changed.refusal == "films takes no apps")
        // One Peel does not know is no plan, never one to go ahead on.
        await #expect(throws: PeelError.self) { try await plan(#"{"state":"later","lands":"live"}"#) }
    }

    /// Published, an app has the name strut answers, and says how it went there.
    @Test(arguments: [
        (#""state":"main","there":{"status":"running"}"#, AppPublished.Outcome.live),
        (#""state":"main""#, .live),
        (#""state":"waiting""#, .waiting),
        (#""state":"main","there":{"status":"waiting","secrets":["K"]}"#, .needsAdmin),
        (#""state":"main","there":{"status":"ask"}"#, .needsAdmin),
        (#""state":"main","there":{"status":"error","error":"no such step"}"#, .failed("no such step")),
    ])
    func howPublishingWent(_ answer: String, _ outcome: AppPublished.Outcome) async throws {
        let (client, stub) = try await strut(publish: #"{"app":"acme/notes/notes",\#(answer)}"#)
        defer { stub.stop() }
        #expect(try await client.publish("notes", to: "films") == AppPublished(name: "acme/notes/notes", outcome: outcome))
        #expect(asked(stub) == ["POST /apps/notes/publish"])
        #expect(HTTPStub.jsonBody(of: stub.requests[0])?["to"] == "films")
    }

    /// A server unlinked, or another come to its id, takes the apps that
    /// keep their data there with it, before strut's peers change; not one
    /// that keeps its data here, nor with the server as it was.
    @Test func anUnlinkedServersAppGoesWithIt() async throws {
        let packages = #"[{"package":"acme/film","home":{"peer":"films"},"team":{"subscription":"s1"}},{"package":"acme/shop","home":{"peer":"films"},"team":{"subscription":"s2"}}]"#
        func sync(_ kept: String?, keepingApps: Bool = false) async throws -> ([String], [String]) {
            let (client, stub) = try await strut(packages: packages, peers: #"{"id":"films","baseUrl":"https://films.one.com"}"#)
            defer { stub.stop() }
            let gone = try await client.syncPeers(kept.map { [StrutPeer(id: "films", baseUrl: $0, token: "t")] } ?? [], keepingApps: keepingApps)
            return (gone.map(\.name), asked(stub))
        }
        let removal = "DELETE /packages/subscriptions/s1?uninstall=1"
        #expect(try await sync(nil) == (["acme/film/creator"], [removal, "DELETE /peers/films"]))
        #expect(try await sync("https://films.two.com") == (["acme/film/creator"], [removal, "PUT /peers/films"]))
        #expect(try await sync("https://films.one.com/") == ([], ["PUT /peers/films"]))
        // The links could not be read: nobody unlinked it.
        #expect(try await sync(nil, keepingApps: true) == ([], ["DELETE /peers/films"]))
    }
}
