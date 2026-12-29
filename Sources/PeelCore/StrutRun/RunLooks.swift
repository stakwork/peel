import CryptoKit
import Foundation

// The assistant looking closer at the person's server (docs/strut-run.md,
// "An hour of looking"). One Touch ID signs a permission for a key made for
// it and kept in memory alone: these looks, on this server, for this long,
// and nothing to hand on. Each look is then a signed request as any other.

/// Something the server tells when asked, and changes nothing: a signed
/// workflow of level `look` that waits to be asked.
public struct RunLook: Sendable, Equatable, Identifiable {
    let action: RunAction
    public var id: String { action.name }
    public var title: String { action.openTitle }

    var json: SignedJSON { action.json }
}

/// Why a look was not taken, for the assistant.
public struct LookProblem: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }

    public static let away = LookProblem("No server of the user's own is connected to Peel now, or it is not answering.")
    static let notAllowed = LookProblem("""
        This Mac's permission does not let the assistant look closer at the server. The user needs a new code from whoever runs it.
        """)
    public static let over = LookProblem("The time the user allowed is over. Ask again.")
    static let slow = LookProblem("The server took the request, but has not answered yet.")
}

/// What one Touch ID would let the assistant do, before it is signed.
public struct LookPlan: Sendable, Equatable {
    /// The longest it may be asked for.
    public static let mostHours = 8

    public let server: String
    public let looks: [RunLook]
    /// How long it is for: what was asked, or less when this Mac's own
    /// permission ends before.
    public let minutes: Int
    /// The permission the hour's is put on top of; nil when this Mac's key is
    /// the organization's own, which signs a first layer.
    let under: RunPermission?
    let trust: BaklavaTrust
    let key: Data

    /// Asks for the person through `keeper`, then makes the key and its permission.
    public func open(with keeper: any ApprovalKeeper, reason: String, now: @escaping @Sendable () -> Date = { Date() }) async throws -> LookHour {
        let mine = Curve25519.Signing.PrivateKey()
        let start = Int64(now().timeIntervalSince1970)
        let until = min(start + Int64(minutes) * 60, under.map { Int64($0.expires.timeIntervalSince1970) } ?? .max)
        guard until > start else { throw RunProblem.permissionExpired }
        var layer: [String: SignedJSON] = [
            // A little before: the server's clock may be behind.
            "nonce": .string(LookHour.nonce()), "from": .int(start - 300), "until": .int(until),
            "holder": .object(["alg": .string("ed25519"), "key": .string(mine.publicKey.rawRepresentation.hex)]),
            "proof": .string("sign"), "pass": .int(0),
            "terms": .object(["who": .string("Assistant"), "servers": .array([.string(server)]),
                              "levels": .array([.string(RunLevel.look.rawValue)]),
                              "workflows": .array(looks.map { .string($0.id) })]),
        ]
        let content = SignedJSON.object([
            "v": .int(1), "org": .string(trust.organization), "app": .string(RunPermission.app),
            "prev": .string(under?.grant.last.id ?? ""), "layer": .object(layer),
        ])
        let signature = try await keeper.sign(Baklava.message("layer", content), reason: reason) { [key] in
            guard $0 == key else { throw RunProblem.permissionForOtherKey }
        }
        layer["sigs"] = BaklavaSignatures(by: key, signature).json
        let below = under?.grant.json.object?["layers"]?.array ?? []
        let grant = SignedJSON.object(["v": .int(1), "org": .string(trust.organization), "app": .string(RunPermission.app),
                                       "layers": .array(below + [.object(layer)])])
        // Read back as the server will.
        let permission = try RunPermission(grant)
        try permission.check(trust, now: now())
        return LookHour(server: server, looks: looks, permission: permission, key: mine)
    }
}

/// The hour while it lasts. The key is here and nowhere else: gone with it.
public struct LookHour: Sendable, Equatable {
    public let server: String
    /// The looks the person was shown, each as it was then.
    private let looks: [RunLook]
    let permission: RunPermission
    private let key: Curve25519.Signing.PrivateKey

    public var until: Date { permission.expires }
    /// Its permission's own id, which **Stop** takes back.
    public var id: String { permission.grant.last.id }

    fileprivate init(server: String, looks: [RunLook], permission: RunPermission, key: Curve25519.Signing.PrivateKey) {
        (self.server, self.looks, self.permission, self.key) = (server, looks, permission, key)
    }

    /// Whether the person was shown this very look: one signed since, under
    /// the same name or a new one, is a new question.
    func covers(_ look: RunLook) -> Bool { looks.contains { $0.action.hash == look.action.hash && $0.id == look.id } }

    public static func == (a: LookHour, b: LookHour) -> Bool { a.id == b.id }

    /// A request for `look`, signed: good for two minutes, once.
    func request(_ look: RunLook, _ input: SignedJSON, now: Date) throws -> (id: String, signed: SignedRequest) {
        guard until > now else { throw LookProblem.over }
        guard covers(look) else { throw LookProblem("The user did not allow \(look.id).") }
        _ = try look.action.values(input)
        let id = Self.nonce(), start = Int64(now.timeIntervalSince1970) - 30
        let content = BaklavaAction.content(
            under: permission.grant, place: server, type: RunSigned.Kind.request.rawValue, id: id,
            from: start, until: min(start + 150, Int64(until.timeIntervalSince1970)),
            body: .object(["workflow": .string(look.id), "workflow_hash": .string(look.action.hash), "input": input]))
        let sent = BaklavaAction.sent(content, signed: try sign("action", content), under: permission.grant)
        guard sent.isMessage, sent.canonical.count <= SignedJSON.maxMessage else { throw RunProblem.unreadable }
        return (id, SignedRequest(key: "servers/\(server)/requests/\(id).json", data: sent.canonical))
    }

    /// Takes the permission back on the server, by its own key: no Touch ID.
    public func revocation() throws -> SignedRequest {
        let content: [String: SignedJSON] = ["v": .int(1), "org": .string(permission.grant.organization), "id": .string(id)]
        let sigs = try sign("revoke", .object(content))
        let sent = SignedJSON.object(["revoke": .object(content.merging(["sigs": sigs.json]) { $1 }), "grant": permission.grant.json])
        return SignedRequest(key: "servers/\(server)/revokes/\(id).json", data: sent.canonical)
    }

    private func sign(_ kind: String, _ content: SignedJSON) throws -> BaklavaSignatures {
        BaklavaSignatures(by: key.publicKey.rawRepresentation, try key.signature(for: Baklava.message(kind, content)))
    }

    /// 16 random bytes.
    static func nonce() -> String { Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).hex }
}

extension RunStore {
    /// The server its door leads to, by the name in its code.
    public var server: String? { door?.server }

    /// The looks the server itself says it takes when asked, each one's own
    /// signature checked, that this Mac's permission covers. By name.
    func looks(now: Date = Date()) async throws -> [RunLook] {
        looks(in: try await authored(now: now))
    }

    private func looks(in all: [RunAction]) -> [RunLook] {
        all.filter { $0.level == .look && $0.every == nil && (isOwner || runPermission?.covers(workflow: $0.name) == true) }.map(RunLook.init)
    }

    /// This Mac's key is the organization's own: a server set up from here.
    var isOwner: Bool {
        guard let trust, let mine = runPermission else { return false }
        return trust.grants.isSatisfied(by: Set(mine.grant.last.holder.keys.map(\.hex)))
    }

    /// What the assistant can ask, and what it can ask the person to approve.
    func offers() async throws -> [String: SignedJSON] {
        let all = try await authored()
        return ["questions": .array(looks(in: all).map(\.json)), "actions": .array(all.filter(mayApprove).map(\.json))]
    }

    /// What the server itself says it runs, each one's own signature checked. By name.
    func authored(now: Date = Date()) async throws -> [RunAction] {
        guard let door, let server = door.server, let signKey = door.signKey, let trust else { throw LookProblem.away }
        guard let info = try await get("servers/\(server)/info.json") else { throw LookProblem.away }
        let body: SignedJSON
        do { body = try RunnerSigned.open(info, kind: "info", server: server, signKey: signKey) } catch { throw LookProblem.away }
        let listed = (body.object?["workflows"]?.array ?? []).compactMap(\.object)
        var actions: [RunAction] = []
        for one in listed {
            guard let name = one["name"]?.string, RunNames.isName(name),
                  let data = try await get("servers/\(server)/workflows/\(name).json"),
                  let authored = try? RunAuthored(data, name: name, server: server, trust: trust, now: now),
                  // The one the server runs, not one put in its place.
                  .string(authored.action.hash) == one["hash"], .string(authored.action.level.rawValue) == one["level"] else { continue }
            actions.append(authored.action)
        }
        return actions.sorted { $0.name < $1.name }
    }

    /// What to ask the person for, so the assistant may take `looks` for `hours`.
    /// `key` is this Mac's approval key.
    func plan(_ looks: [RunLook], hours: Int, key: Data?, now: Date = Date()) throws -> LookPlan {
        guard let server = door?.server, let trust, let permission = runPermission, let key, !looks.isEmpty else { throw LookProblem.notAllowed }
        // The organization's own key signs a first layer: a server set up from this Mac.
        if trust.grants.isSatisfied(by: [key.hex]) {
            return LookPlan(server: server, looks: looks, minutes: hours * 60, under: nil, trust: trust, key: key)
        }
        try check(permission, key: key, now: now)
        guard permission.covers(server: server), permission.allows(.look), permission.grant.last.pass > 0 else { throw LookProblem.notAllowed }
        let left = Int((permission.expires.timeIntervalSince(now) / 60).rounded(.up))
        return LookPlan(server: server, looks: looks, minutes: min(hours * 60, left), under: permission, trust: trust, key: key)
    }

    /// Takes one look and waits for the server's own signed answer, for as
    /// long as `goOn`: the tunnel's port may be another program's after it.
    func take(_ look: RunLook, _ input: SignedJSON, in hour: LookHour, within: Duration = .seconds(45),
              while goOn: @Sendable () async -> Bool = { true }) async throws -> SignedJSON {
        guard let door, door.server == hour.server, door.signKey != nil else { throw LookProblem.away }
        let (id, request) = try hour.request(look, input, now: Date())
        try await send(request)
        return try Self.output(of: try await answer(to: id, on: hour.server, within: within, while: goOn))
    }

    /// The server's own signed word on the request `id`, waited for until it is done with it.
    func answer(to id: String, on server: String, within: Duration, while goOn: @Sendable () async -> Bool) async throws -> [String: SignedJSON] {
        guard let door, door.server == server, let signKey = door.signKey else { throw LookProblem.away }
        let end = ContinuousClock.now + within
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(500))
            guard await goOn() else { throw LookProblem.away }
            guard let data = try await get("servers/\(server)/results/\(id).json") else { continue }
            guard let body = try? RunnerSigned.open(data, kind: "result", server: server, signKey: signKey).object,
                  body["id"] == .string(id) else { throw LookProblem("The answer is not signed by the user's server, so it was not used.") }
            if body["status"]?.string != "running" { return body }
        }
        throw LookProblem.slow
    }

    /// What came of it, or why it was not done.
    static func output(of body: [String: SignedJSON]) throws(LookProblem) -> SignedJSON {
        if body["status"]?.string == "done" { return body["output"] ?? .object([:]) }
        throw LookProblem("The server did not do it: " + why(body))
    }

    static func why(_ body: [String: SignedJSON]) -> String {
        let error = body["error"]?.object
        let why = [error?["code"]?.string, error?["message"]?.string].compactMap { $0 }.joined(separator: ": ")
        return TextLine.clean(why.isEmpty ? "it gave no reason" : why, max: 500)
    }
}

/// What the assistant's step on this Mac's strut asks (`ServerStep`), as
/// JSON. With no `look` it asks which there are.
public struct LookAsk: Sendable {
    private let look: String?
    private let input: SignedJSON
    private let hours: Int
    /// The server it is for, by its name on this Mac; nil when none was named.
    public let server: String?
    /// It asks which looks there are.
    public var isList: Bool { look == nil }
    /// The turn that asks, so that a no holds for all of it.
    public let turn: String?
    /// The turn is strut's own, a job having ended: the person said nothing.
    public let isWake: Bool
    /// The coding agent that reads the answer, and the model picked for the
    /// turn; nil for strut's own agent, and for the connected model.
    public let agent: String?
    public let model: String?

    /// Nil for anything else.
    public init?(_ data: Data) {
        guard var fields = try? SignedFields(SignedJSON(data)) else { return nil }
        let (look, input, hours) = (fields.optional("question"), fields.optional("input"), fields.optional("hours"))
        let server = fields.optional("server")
        let (turn, wake, agent, model) = (fields.optional("turn"), fields.optional("wake"), fields.optional("agent"), fields.optional("model"))
        guard [server, turn, agent, model].allSatisfy({ $0 == nil || $0?.string != nil }) else { return nil }
        self.server = server?.string
        (self.turn, isWake, self.agent, self.model) = (turn?.string, wake == .bool(true), agent?.string, model?.string)
        guard (try? fields.done()) != nil, look == nil || look?.string != nil, hours == nil || hours?.int != nil else { return nil }
        self.look = look?.string
        self.input = input ?? .object([:])
        self.hours = Int(min(max(hours?.int ?? 1, 1), Int64(LookPlan.mostHours)))
    }

    /// The look it asks for on `store`'s server, checked. Throws for none, one
    /// there is none of, or with a value outside its limits: before anyone is
    /// asked, so nobody says yes to what can't be sent.
    public func find(on store: RunStore) async throws -> Ready {
        let looks = try await store.looks()
        guard let look else { throw LookProblem("Name a question.") }
        guard let one = looks.first(where: { $0.id == look }) else {
            throw LookProblem(looks.isEmpty ? "There is nothing more this Mac may look at on the server."
                : "There is no question \(TextLine.clean(look, max: 60)). There are: \(looks.map(\.id).joined(separator: ", ")).")
        }
        _ = try one.action.values(input)
        return Ready(look: one, input: input, looks: looks, hours: hours)
    }

    public struct Ready: Sendable {
        let look: RunLook
        let input: SignedJSON
        let looks: [RunLook]
        let hours: Int

        /// What to ask the person: every look there is, not this one alone.
        public func plan(on store: RunStore, key: Data?) throws -> LookPlan { try store.plan(looks, hours: hours, key: key) }

        public func isCovered(by hour: LookHour) -> Bool { hour.covers(look) }

        public func take(on store: RunStore, in hour: LookHour, while goOn: @Sendable () async -> Bool) async throws -> LookReply {
            .done(try await store.take(look, input, in: hour, while: goOn).canonical)
        }
    }
}

/// What the step is told.
public enum LookReply: Sendable, Equatable {
    /// What the server answered, as JSON.
    case done(Data)
    /// The person said no, pressed Stop, or did not answer.
    case denied, stopped, unanswered
    case failed(String)

    /// What there is to ask each of `servers`, and what it can do, by its name on this Mac; one
    /// with no store is away. One that fails says so beside the others.
    public static func questions(of servers: [(name: String, store: RunStore?)]) async -> LookReply {
        await withTaskGroup(of: (Int, SignedJSON).self) { group in
            for (place, server) in servers.enumerated() {
                group.addTask {
                    do {
                        guard let store = server.store else { throw LookProblem.away }
                        return (place, .object(try await store.offers().merging(["server": .string(server.name)]) { $1 }))
                    } catch {
                        return (place, .object(["server": .string(server.name), "error": .string("\(error)")]))
                    }
                }
            }
            var all: [(Int, SignedJSON)] = []
            for await one in group { all.append(one) }
            return .done(SignedJSON.object(["servers": .array(all.sorted { $0.0 < $1.0 }.map(\.1))]).canonical)
        }
    }

    public var data: Data {
        switch self {
        case .done(let result): Data(#"{"status":"done","result":"#.utf8) + result + Data("}".utf8)
        case .denied: Data(#"{"status":"denied"}"#.utf8)
        case .stopped: Data(#"{"status":"stopped"}"#.utf8)
        case .unanswered: Data(#"{"status":"unanswered"}"#.utf8)
        case .failed(let why): SignedJSON.object(["status": .string("failed"), "error": .string(why)]).canonical
        }
    }
}
