import Foundation

/// Everything one Touch ID would sign for the person's own server: a new
/// permission for this Mac or the one it has, and what is signed under it.
/// Made before the person is asked, so what the screen shows is what is signed.
public struct ServerSigning: Sendable, Equatable {
    /// Something the server will do by itself or when asked.
    public struct Action: Sendable, Equatable, Identifiable {
        public let id: String
        /// What it does: its title, or for one that changes something its maker's
        /// words for each step, with the step's own name beside them.
        public let does: [String]
        /// It never runs by itself: only once the person approved that one time.
        public let asksFirst: Bool

        init(_ action: RunAction) {
            id = action.name
            let effects = action.level == .look ? [] : action.effects
            // A title that shows nothing, approved before those were refused: its name.
            does = effects.isEmpty ? [TextLine.isBlank(action.openTitle) ? action.name : action.openTitle] : effects
            asksFirst = action.every == nil
        }
    }

    /// What an update leaves out, which was approved before and goes on until then.
    public struct Left: Sendable, Equatable {
        public let does: [String]
        public let until: Date
    }

    /// What it will hold once signed.
    public struct Signed: Sendable {
        let approved: ServerSetup.Approved
        let objects: [String: Data]
    }

    struct Part: Sendable, Equatable {
        let kind: RunSigned.Kind
        /// Its key there, without the server and `.json`: `workflows/watch`.
        let place: String
        let content: SignedJSON
    }

    public let can: [String]
    /// What bounds it whatever its maker's words say: the steps that may use
    /// each pass and the pass's own limits, then each action's steps.
    public let bounds: [String]
    /// Who else may use the server, by name, when their list is signed too.
    public let people: [String]
    public let actions: [Action]
    /// What the server may go on doing though the app no longer has it.
    public let left: [Left]
    /// When all of it runs out.
    public let until: Date

    /// A new permission before it is signed; nil under the one there is.
    let layer: SignedJSON?
    let grant: BaklavaGrant
    let parts: [Part]
    let trust: BaklavaTrust
    let owner: Data
    let next: ServerSetup.Approved

    /// Asks for the person through `keeper`, once, then signs all of it and
    /// reads it back as the server will. `reason` finishes the system's "Peel
    /// is trying to …".
    public func sign(with keeper: any ApprovalKeeper, reason: String) async throws -> Signed {
        let messages = (layer.map { [Baklava.message("layer", $0)] } ?? []) + parts.map { Baklava.message("action", $0.content) }
        var signatures = try await keeper.sign(messages, reason: reason) { [owner] key in
            guard key == owner else { throw ServerProblem.notASetup }
        }[...]
        guard signatures.count == messages.count else { throw RunProblem.notConfirmed }
        var grant = grant
        if layer != nil { grant = try Self.grant(grant.json, signed: BaklavaSignatures(by: owner, signatures.removeFirst())) }
        let now = Date()
        var objects: [String: Data] = [:]
        for (part, signature) in zip(parts, signatures) {
            let data = BaklavaAction.sent(part.content, signed: BaklavaSignatures(by: owner, signature), under: grant).canonical
            guard data.count <= SignedJSON.maxMessage else { throw ServerProblem.tooBig }
            try RunSigned(data).check(part.kind, server: next.server, trust: trust, now: now)
            objects["servers/\(next.server)/\(part.place).json"] = data
        }
        let approved = ServerSetup.Approved(server: next.server, signKey: next.signKey, file: next.file,
                                            grant: grant.json.canonical, bodies: next.bodies, dropped: next.dropped)
        return Signed(approved: approved, objects: objects)
    }

    /// `grant`, of one layer, with other signatures on it.
    fileprivate static func grant(_ grant: SignedJSON, signed: BaklavaSignatures) throws -> BaklavaGrant {
        guard var fields = grant.object, var layer = fields["layers"]?.array?.first?.object else { throw SignedJSON.Unreadable() }
        layer["sigs"] = signed.json
        fields["layers"] = .array([.object(layer)])
        return try BaklavaGrant(.object(fields))
    }
}

extension ServerSetup {
    typealias Fetch = @Sendable (String) async throws(RunProblem) -> Data?

    private struct Item {
        let kind: RunSigned.Kind
        let place: String
        let body: SignedJSON
    }

    /// Everything the app's file asks for, checked against what the server
    /// `server`, whose key in its code is `signKey`, offers: to approve it, or
    /// an update of it.
    public func approval(on store: RunStore, server: String, signKey: String) async throws -> ServerSigning {
        try await approval(server: server, signKey: signKey, now: Date()) { key throws(RunProblem) in try await store.get(key) }
    }

    /// What was approved, once more for as long: the same bodies under a new permission.
    public func renewal(on store: RunStore) async throws -> ServerSigning {
        try await renewal(now: Date()) { key throws(RunProblem) in try await store.get(key) }
    }

    /// `people` as the whole list of who may use the server.
    public func approval(of people: [ServerPerson], on store: RunStore) async throws -> ServerSigning {
        try await approval(of: people, now: Date()) { key throws(RunProblem) in try await store.get(key) }
    }

    func approval(server: String, signKey: String, now: Date, fetch: Fetch) async throws -> ServerSigning {
        guard let file = try? ServerFile(SignedJSON(file), kept: approved?.file == file), RunNames.isName(server) else { throw ServerProblem.badFile }
        // Another server's is no list of this one's.
        let before = approved.flatMap { $0.server == server && $0.signKey == signKey ? $0 : nil }
        // One that comes back goes on from its last version: the server takes none below it.
        let kept = (before?.dropped ?? [:]).mapValues(\.body).merging(before?.bodies ?? [:]) { $1 }
        let trust = try BaklavaTrust(SignedJSON(trust))
        var items: [Item] = []
        for pass in file.passes {
            let key = "servers/\(server)/offers/\(pass.name).json"
            guard let data = try await get(key, fetch) else { throw ServerProblem.notReady }
            let body = try Self.offered(data, for: pass, server: server, signKey: signKey, trust: trust)
            items.append(Item(kind: .secret, place: "secrets/\(pass.name)", body: body))
        }
        // Only ever the app's own: never one the server sent.
        for (body, action) in zip(file.workflows, file.actions) {
            items.append(try await next(.workflow, "workflows/\(action.name)", body, server: server, kept: kept, trust: trust, fetch))
        }
        if let macs = kept["macs"], let list = try SignedJSON(macs).object?["macs"] {
            let there = try await self.list(server: server, signKey: signKey, fetch).version
            items.append(try await next(.macs, "macs", ["macs": list], server: server, kept: kept, above: there, trust: trust, fetch))
        }
        return try signing(items, server: server, signKey: signKey, file: file, under: nil, now: now)
    }

    func renewal(now: Date, fetch: Fetch) async throws -> ServerSigning {
        guard let approved, let file = try? ServerFile(SignedJSON(approved.file), kept: true) else { throw ServerProblem.notASetup }
        let trust = try BaklavaTrust(SignedJSON(trust))
        var items: [Item] = []
        for (place, body) in approved.bodies.sorted(by: { $0.key < $1.key }) {
            let kind: RunSigned.Kind = place == "macs" ? .macs : place.hasPrefix("secrets/") ? .secret : .workflow
            // One the app no longer has runs out with its old permission.
            guard kind != .workflow || file.actions.contains(where: { place == "workflows/\($0.name)" }) else { continue }
            items.append(try await latest(kind, place, body, server: approved.server, trust: trust, fetch))
        }
        return try signing(items, server: approved.server, signKey: approved.signKey, file: file, under: nil, now: now)
    }

    func approval(of people: [ServerPerson], now: Date, fetch: Fetch) async throws -> ServerSigning {
        guard let approved, let file = try? ServerFile(SignedJSON(approved.file), kept: true) else { throw ServerProblem.notASetup }
        let permission = try RunPermission(SignedJSON(approved.grant)), trust = try BaklavaTrust(SignedJSON(trust))
        guard permission.expires > now else { throw ServerProblem.ended }
        guard Set(people.map(\.key)).count == people.count, Set(people.map(\.name)).count == people.count,
              Set(people.map(\.host)).count == people.count else { throw ServerProblem.keyTaken }
        let there = try await self.list(server: approved.server, signKey: approved.signKey, fetch).version
        let item = try await next(.macs, "macs", ["macs": .array(people.map(\.json))], server: approved.server,
                                  kept: approved.bodies, above: there, trust: trust, fetch)
        return try signing([item], server: approved.server, signKey: approved.signKey, file: file, under: permission.grant, now: now)
    }

    /// The version of the list of people the server says it has, and when it
    /// said so; 0 for none, or when it says nothing its key signed.
    func list(server: String, signKey: String, _ fetch: Fetch) async throws -> (version: Int64, at: Date?) {
        guard let data = try await get("servers/\(server)/info.json", fetch),
              let info = try? RunnerSigned.open(data, kind: "info", server: server, signKey: signKey) else { return (0, nil) }
        return (info.object?["macs"]?.int ?? 0, info.object?["at"]?.string.flatMap { Date(iso8601: $0) })
    }

    private func get(_ key: String, _ fetch: Fetch) async throws -> Data? {
        do { return try await fetch(key) } catch { throw problem(error) }
    }

    // MARK: What the server offers

    /// The body to sign for `pass`: only one the server of the code signed, that
    /// obeys this Mac's owner, and that may do exactly what the app's file says.
    private static func offered(_ data: Data, for pass: ServerFile.Pass, server: String, signKey: String,
                                trust: BaklavaTrust) throws(ServerProblem) -> SignedJSON {
        let secret: SignedJSON, limits: SignedJSON, obeys: String
        do {
            let body = try RunnerSigned.open(data, kind: "offer", server: server, signKey: signKey)
            var fields = try SignedFields(body)
            (secret, limits) = (try fields.value("secret"), try fields.value("limits"))
            obeys = try fields.hex("trust", bytes: 32)
            _ = try fields.string("at")
            try fields.done()
        } catch { throw .notTrusted }
        guard obeys == trust.id else { throw .otherOwner }
        guard limits == pass.limits, var fields = try? SignedFields(secret),
              (try? fields.string("name")) == pass.name, let steps = try? fields.value("steps"),
              steps == .array(pass.steps.map(SignedJSON.string)) else { throw .otherThanTheApp }
        guard let version = try? fields.int("version"), version >= 1, (try? fields.value("binding"))?.object != nil,
              (try? fields.string("sealed")) != nil, (try? fields.done()) != nil, secret.isMessage else { throw .notTrusted }
        return secret
    }

    // MARK: Versions

    /// `content` with the version it has to have: the same as the last one's
    /// if nothing in it changed, or one more. Anyone with the code can put
    /// one there with the highest version there is, after which no other
    /// would count: one that isn't ours is not counted from, and after it
    /// comes the time, which is above any counted from 1. Never at or below
    /// `above`, which the server has already gone past.
    private func next(_ kind: RunSigned.Kind, _ place: String, _ content: [String: SignedJSON], server: String, kept: [String: Data],
                      above: Int64 = 0, trust: BaklavaTrust, _ fetch: Fetch) async throws -> Item {
        let (last, foreign) = try await last(kind, place, kept[place], server: server, trust: trust, fetch)
        let version = last?.object?["version"]?.int ?? 0
        func body(_ version: Int64) -> SignedJSON { .object(content.merging(["version": .int(version)]) { $1 }) }
        if let last, version >= above, last == body(version) { return Item(kind: kind, place: place, body: last) }
        let next = foreign && last == nil ? max(1, Int64(Date().timeIntervalSince1970)) : version + 1
        return Item(kind: kind, place: place, body: body(max(next, above + 1)))
    }

    private func latest(_ kind: RunSigned.Kind, _ place: String, _ kept: Data, server: String, trust: BaklavaTrust,
                        _ fetch: Fetch) async throws -> Item {
        let last = try await last(kind, place, kept, server: server, trust: trust, fetch).body
        return Item(kind: kind, place: place, body: try last ?? SignedJSON(kept))
    }

    /// The last body of ours at `place`: the one kept here, or the server's if
    /// it is newer and was signed under this same owner, though it may have
    /// run out. `foreign` when what is there is not ours.
    private func last(_ kind: RunSigned.Kind, _ place: String, _ kept: Data?, server: String, trust: BaklavaTrust,
                      _ fetch: Fetch) async throws -> (body: SignedJSON?, foreign: Bool) {
        let kept = try kept.map { try SignedJSON($0) }
        guard let data = try await get("servers/\(server)/\(place).json", fetch) else { return (kept, false) }
        guard let there = try? RunSigned(data),
              (try? there.check(kind, server: server, trust: trust, now: Date(timeIntervalSince1970: TimeInterval(there.action.times.from)))) != nil,
              let version = there.action.body.object?["version"]?.int,
              // Its own name, not another's put in its place.
              kind == .macs || there.action.body.object?["name"]?.string.map({ place.hasSuffix("/" + $0) }) == true
        else { return (kept, true) }
        return (version > kept?.object?["version"]?.int ?? 0 ? there.action.body : kept, false)
    }

    // MARK: What would be signed

    /// `items` under a new permission for the owner, or `under` the one there is.
    private func signing(_ items: [Item], server: String, signKey: String, file: ServerFile, under: BaklavaGrant?,
                         now: Date) throws -> ServerSigning {
        // A little before: the server's clock may be behind.
        let from = Int64(now.timeIntervalSince1970) - 300, blank = BaklavaSignatures(by: owner, Data(count: 64))
        var layer: SignedJSON?, grant: BaklavaGrant
        if let under {
            grant = under
        } else {
            let trust = try BaklavaTrust(SignedJSON(trust))
            let content: [String: SignedJSON] = [
                "nonce": .string(Self.nonce()), "from": .int(from), "until": .int(from + 300 + Self.lasts),
                "holder": Self.signer(owner), "proof": .string("sign"), "pass": .int(0),
                "terms": .object(["who": .string("Owner"), "servers": .array([.string(server)]),
                                  "levels": .array(RunLevel.allCases.map { .string($0.rawValue) })]),
            ]
            layer = .object(["v": .int(1), "org": .string(trust.organization), "app": .string(RunPermission.app), "prev": .string(""),
                             "layer": .object(content)])
            grant = try BaklavaGrant(.object([
                "v": .int(1), "org": .string(trust.organization), "app": .string(RunPermission.app),
                "layers": .array([.object(content.merging(["sigs": blank.json]) { $1 })]),
            ]))
        }
        let until = Int64(grant.expires.timeIntervalSince1970)
        let parts = items.map { item in
            ServerSigning.Part(kind: item.kind, place: item.place, content: BaklavaAction.content(
                under: grant, place: server, type: item.kind.rawValue, id: Self.nonce(),
                from: from, until: min(until, from + item.kind.most), body: item.body))
        }
        // Nobody is asked to approve what no server would take.
        for part in parts {
            let sent = BaklavaAction.sent(part.content, signed: blank, under: grant)
            guard sent.isMessage, sent.canonical.count <= SignedJSON.maxMessage else { throw ServerProblem.tooBig }
        }
        // The list alone, or all there is.
        var bodies = under == nil ? [:] : approved?.bodies ?? [:]
        for item in items { bodies[item.place] = item.body.canonical }
        let dropped = approved.map { $0.server == server && $0.signKey == signKey ? Self.dropped($0, by: file, at: now) : [:] } ?? [:]
        let left = dropped.sorted { $0.key < $1.key }.map { place, one in
            ServerSigning.Left(does: (try? RunAction(SignedJSON(one.body), kept: true)).map { ServerSigning.Action($0).does }
                ?? [String(place.trimmingPrefix("workflows/"))], until: one.until)
        }
        let people = items.first { $0.kind == .macs }?.body.object?["macs"]?.array?.compactMap { try? ServerPerson($0).name } ?? []
        return ServerSigning(can: file.can, bounds: file.passes.map(\.bounds) + file.actions.map(\.bounds), people: people,
                             actions: file.actions.map(ServerSigning.Action.init), left: left, until: grant.expires, layer: layer, grant: grant, parts: parts,
                             trust: try BaklavaTrust(SignedJSON(trust)), owner: owner,
                             next: Approved(server: server, signKey: signKey, file: file.json.canonical,
                                            grant: grant.json.canonical, bodies: bodies, dropped: dropped))
    }

    /// The workflows approved before that `file` has no more, and that have not ended.
    private static func dropped(_ before: Approved, by file: ServerFile, at now: Date) -> [String: Approved.Dropped] {
        var all = before.dropped ?? [:]
        if let ends = try? RunPermission(SignedJSON(before.grant)).expires {
            for (place, body) in before.bodies where place.hasPrefix("workflows/") { all[place] = .init(body: body, until: ends) }
        }
        return all.filter { place, one in one.until > now && !file.actions.contains { place == "workflows/\($0.name)" } }
    }

    /// 16 random bytes.
    private static func nonce() -> String { Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).hex }
}

/// What a server signed about itself (strut-run's docs/FORMATS.md, "What the
/// runner signs"), with the key in its connection code.
enum RunnerSigned {
    /// Its body, once `signKey` signed it for this `kind` and `server`.
    static func open(_ data: Data, kind: String, server: String, signKey: String) throws -> SignedJSON {
        var fields = try SignedFields(SignedJSON(data))
        let version = try fields.int("v"), its = (kind: try fields.string("kind"), server: try fields.string("server"))
        let body = try fields.value("body"), signature = try fields.hex("sig", bytes: 64)
        try fields.done()
        let key = try BaklavaKey(.object(["alg": .string("ed25519"), "key": .string(signKey)]))
        let message = Data("strut-run/v1/\(kind)\n".utf8) + SignedJSON.object(["server": .string(server), "body": body]).canonical
        guard version == 1, its == (kind, server), let signature = Data(hex: signature), key.signed(message, signature) else {
            throw SignedJSON.Unreadable()
        }
        return body
    }
}
