import AgentKit
import Foundation
import PeelCore

// A linked Stadeum server's app on this Mac (docs/box-apps.md, "Run on this
// Mac"): Peel's strut follows its package on that server, a peer there, and
// takes each new version by itself. The app keeps its data on the server
// (strut's `STRUT_SHARED_DATA=home`).
extension AutomationsClient {
    /// Adds `app`, read from the linked server `peer`, and waits until it is
    /// in. Nothing of it stays when it can't be added, but one followed
    /// before still is.
    public func addApp(_ app: AppPackage, from peer: String) async throws {
        let (id, isNew) = try await following(app.package, on: peer)
        let body: AgentKit.JSONValue = .object(["peer": .string(peer), "package": .string(app.package), "channel": .string("main")])
        _ = try await call("PUT", "packages/subscriptions/\(id)", body, what: "the app")
        do {
            // Its pages are built as it goes in.
            let outcome = try await call("POST", "packages/subscriptions/\(id)/sync", what: "the app", slow: true)
            if let problem = Self.problem(outcome, app) { throw problem }
        } catch {
            if isNew { _ = try? await call("DELETE", "packages/subscriptions/\(id)?uninstall=1", what: "the app", slow: true) }
            throw error
        }
    }

    /// What publishing the app `name` to the linked server `peer` would do.
    /// Throws for an app that is not the person's to publish there.
    public func publishPlan(of name: String, to peer: String) async throws -> AppPublishPlan {
        let answer = try await call("GET", "apps/\(Self.escaped(path: name))/publish?to=\(Self.escaped(path: peer))", what: "the app")
        guard let plan = AppPublishPlan(reply: Data(answer.jsonString.utf8)) else { throw PeelError("strut's reply was unreadable.") }
        return plan
    }

    /// Publishes the app `name` to the linked server `peer`. Its first time
    /// gives it the server's name for it, here too, with all it has.
    public func publish(_ name: String, to peer: String) async throws -> AppPublished {
        // It is built here, and opens there, before strut answers.
        let answer = try await call("POST", "apps/\(Self.escaped(path: name))/publish", .object(["to": .string(peer)]), what: "the app", slow: true)
        guard let now = answer["app"]?.string, AgentArtifact.Handle.isAppName(now) else { throw PeelError("strut's reply was unreadable.") }
        let there = answer["there"]
        let outcome: AppPublished.Outcome = switch there?["status"]?.string {
        case _ where answer["state"]?.string == "waiting": .waiting
        case "waiting", "ask": .needsAdmin
        case "error": .failed(TextLine.clean(there?["error"]?.string ?? "", max: 300))
        default: .live
        }
        return AppPublished(name: now, outcome: outcome)
    }

    /// Takes `package`, added from a linked server, off this Mac. What it
    /// keeps on the server stays there. Refused while it was changed here.
    public func removeApp(_ package: String) async throws {
        let here = try await call("GET", "packages", what: "the apps")["packages"]?.array?.first { $0["package"]?.string == package }
        guard let id = here?["team"]?["subscription"]?.string else {
            throw PeelError(String(localized: "This app wasn't added from a Stadeum.", table: "Shared"))
        }
        guard here?["changes"]?.array?.isEmpty != false else {
            throw PeelError(String(localized: "You changed this app on this Mac. Ask your assistant to send the changes to the Stadeum or undo them, then remove it.", table: "Shared"))
        }
        _ = try await call("DELETE", "packages/subscriptions/\(id)?uninstall=1", what: "the app", slow: true)
    }

    /// Takes the apps that keep their data on `peers` off this Mac: with the
    /// server unlinked they reach nothing. One changed here stays.
    func removeApps(from peers: Set<String>) async -> [WorkspaceApp] {
        let theirs = ((try? await ownApps()) ?? []).filter { $0.shared && $0.home.map(peers.contains) == true }
        var gone: [WorkspaceApp] = []
        for (package, apps) in Dictionary(grouping: theirs, by: \.package) {
            if let package, (try? await removeApp(package)) != nil { gone += apps }
        }
        return gone
    }

    /// The id `package` on `peer` is followed under, one of its own when it
    /// is not yet: `<peer>.<publisher>.<name>`, as strut names one itself.
    private func following(_ package: String, on peer: String) async throws -> (id: String, isNew: Bool) {
        let all = try await call("GET", "packages/subscriptions", what: "the apps")["subscriptions"]?.array ?? []
        if let here = all.first(where: { $0["peer"]?.string == peer && $0["package"]?.string == package }), let id = here["id"]?.string {
            return (id, false)
        }
        let id = "\(peer).\(package.replacing("/", with: "."))"
        guard id.count > 64 || all.contains(where: { $0["id"]?.string == id }) else { return (id, true) }
        return ("\(id.prefix(56))-\(UUID().uuidString.prefix(6).lowercased())", true)
    }

    /// Why strut's read of what it follows left the app out; nil once it is in.
    static func problem(_ outcome: AgentKit.JSONValue, _ app: AppPackage) -> PeelError? {
        switch outcome["status"]?.string {
        case "applied", "current": return nil
        case "waiting":
            let missing = (outcome["waiting"]?["secrets"]?.array ?? []).compactMap(\.string).map { TextLine.clean($0, max: 80) }
            return PeelError(String(localized: "\(app.name) needs \(missing.formatted()) on this Mac first. Ask your assistant to add it.", table: "Shared"))
        case "held":
            return PeelError(String(localized: "You already have \(app.name) from somewhere else.", table: "Shared"))
        default:
            return PeelError(TextLine.clean(outcome["error"]?.string ?? "strut's reply was unreadable.", max: 300))
        }
    }
}
