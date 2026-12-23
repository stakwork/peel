import Foundation

/// What a permission lets its holder do.
enum RunLevel: String, Sendable, CaseIterable { case look, fix, author }

/// A strut-run permission: a Baklava grant with strut-run's own terms
/// (docs/FORMATS.md, "A permission"). Every layer's terms apply.
struct RunPermission: Sendable, Equatable {
    static let app = "strut-run"

    /// One layer's terms. They only limit, and one Peel does not know refuses
    /// the permission: it could be a limit.
    struct Terms: Sendable, Equatable {
        let who: String
        let servers: [String]
        let levels: Set<RunLevel>
        let workflows: [String]?
        /// The most of each unit one run may use, e.g. `sats`.
        let limits: [String: Int64]

        init(_ json: SignedJSON) throws {
            var fields = try SignedFields(json)
            who = try fields.string("who")
            servers = try SignedFields.names(fields.value("servers"), RunNames.isName)
            levels = Set(try SignedFields.names(fields.value("levels")) { RunLevel(rawValue: $0) != nil }.compactMap(RunLevel.init))
            workflows = try fields.optional("workflows").map { try SignedFields.names($0, RunNames.isName) }
            limits = try fields.optional("limits").map { json in
                guard let units = json.object, !units.isEmpty, units.keys.allSatisfy(RunNames.isField) else { throw SignedJSON.Unreadable() }
                return try units.mapValues { json in
                    guard let most = json.int, most > 0 else { throw SignedJSON.Unreadable() }
                    return most
                }
            } ?? [:]
            try fields.done()
            guard RunNames.isLabel(who) else { throw SignedJSON.Unreadable() }
        }
    }

    let grant: BaklavaGrant
    /// Each layer's, the organization's first.
    let terms: [Terms]

    init(_ json: SignedJSON) throws {
        grant = try BaklavaGrant(json)
        terms = try grant.layers.map { try Terms($0.terms) }
    }

    func check(_ trust: BaklavaTrust, now: Date) throws(BaklavaRefusal) { try grant.check(trust, app: Self.app, now: now) }

    var expires: Date { grant.expires }
    /// Whoever signs under it, as the last layer names them.
    var who: String { terms[terms.count - 1].who }

    func covers(server: String) -> Bool { terms.allSatisfy { $0.servers.contains(server) } }
    func allows(_ level: RunLevel) -> Bool { terms.allSatisfy { $0.levels.contains(level) } }
    func covers(workflow: String) -> Bool { terms.allSatisfy { $0.workflows?.contains(workflow) ?? true } }
    /// The least any layer lets one run use of `unit`; nil for no limit.
    func limit(_ unit: String) -> Int64? { terms.compactMap { $0.limits[unit] }.min() }
    /// The only workflows every layer covers, nil for no such limit.
    var workflows: [String]? { terms.compactMap(\.workflows).first?.filter(covers(workflow:)) }

    /// Whether `key` signs under it with nobody else's help. Peel does not add
    /// its signature to a group's.
    func isHeld(by key: Data) -> Bool {
        guard !grant.last.carries, let mine = grant.last.holder.keys.first(where: { $0.isEd25519(key) }) else { return false }
        return grant.last.holder.isSatisfied(by: [mine.hex])
    }
}

/// Something a person signed for a server, as the store holds it:
/// `{ "action", "grant" }`.
struct RunSigned: Sendable, Equatable {
    /// What strut-run takes, and how long each may last.
    enum Kind: String {
        case request, workflow, secret, macs
        var most: Int64 { self == .request ? 600 : 365 * 86_400 }
    }

    let action: BaklavaAction
    let permission: RunPermission

    init(_ data: Data) throws {
        var fields = try SignedFields(SignedJSON(message: data))
        action = try BaklavaAction(fields.value("action"))
        permission = try RunPermission(fields.value("grant"))
        try fields.done()
    }

    func check(_ kind: Kind, server: String, trust: BaklavaTrust, now: Date) throws(BaklavaRefusal) {
        try permission.check(trust, now: now)
        try action.check(under: permission.grant, place: server, type: kind.rawValue, most: kind.most, now: now)
    }

    var expires: Date { min(action.times.end, permission.expires) }
}
