import Foundation

/// A link asking for an approval,
/// `peel://strut-run/approve?store=private-server&server=<name>&proposal=<id>`:
/// one waiting on the person's private server, whose address a page never
/// learns. It says only where to look: any page can open one, so nothing in
/// it is ever shown as what would be approved.
public struct RunApprovalLink: Sendable, Equatable {
    public let server: String
    public let proposal: String

    public init?(peelLink link: URL) {
        guard let values = PeelLink.values(link, host: "strut-run", path: "/approve", names: ["store", "server", "proposal"]),
              values["store"] == "private-server" else { return nil }
        self.init(server: values["server"], proposal: values["proposal"])
    }

    init?(server: String?, proposal: String?) {
        guard let server, RunNames.isName(server), let proposal, RunNames.isID(proposal) else { return nil }
        self.server = server
        self.proposal = proposal
    }

    /// Where the store has the request.
    var key: String { "servers/\(server)/proposals/\(proposal).json" }

    /// Whether `url` is meant for this screen at all, well formed or not.
    public static func isMeant(by url: URL) -> Bool {
        url.scheme?.lowercased() == "peel" && url.host?.lowercased() == "strut-run"
    }
}

/// What this Peel may approve on the person's private server
/// (docs/server-tunnel.md), from the code the server's owner gave: the
/// organization whose signature counts there, and the permission it gave this
/// Peel's approval key. A link never adds or changes one. Kept in
/// `Profile.runStores`; where the server is and its token are the tunnel's.
public struct RunStore: Codable, Sendable, Equatable {
    /// The organization's trust record and its permission, as JSON.
    let trustJSON: Data
    let grantJSON: Data
    /// The last requests approved from here, `<server>/<id>`: not asked again.
    var approved: [String] = []
    /// Where the server is now; never kept.
    private(set) var door: Door?

    private enum CodingKeys: String, CodingKey { case trustJSON, grantJSON, approved }

    /// The server through its tunnel: the port on this Mac, new each time, and
    /// what the code Peel connected with says: its token, the server's name
    /// and the key it signs with.
    public struct Door: Sendable, Equatable {
        public let url: URL
        let token: String
        public let server: String?
        public let signKey: String?

        public init?(port: Int, token: String, server: String? = nil, signKey: String? = nil) {
            guard let url = Seller.base("http://127.0.0.1:\(port)") else { return nil }
            self.url = url
            self.token = token
            self.server = server
            self.signKey = signKey
        }
    }

    /// This one, reached through `door`.
    public func through(_ door: Door?) -> RunStore {
        var store = self
        store.door = door
        return store
    }

    /// Reads a code's `{ "trust", "permission" }`: nothing in it is secret.
    /// Throws unless the organization signed the permission, it has not run
    /// out, and it is for `key` (this Peel's approval key) on `server`.
    public init(_ text: String, server: String, key: Data, now: Date = Date()) throws(RunProblem) {
        guard var fields = try? SignedFields(SignedJSON(Data(text.utf8))),
              let trust = try? fields.value("trust"), (try? BaklavaTrust(trust)) != nil,
              let grant = try? fields.value("permission"), (try? fields.done()) != nil,
              grant.isMessage, let permission = try? RunPermission(grant) else { throw .permissionNotTrusted }
        trustJSON = trust.canonical
        grantJSON = grant.canonical
        try check(permission, key: key, now: now)
        guard permission.covers(server: server) else { throw .permissionForOtherServer }
    }

    /// One set up from this Mac: its record and permission are its own (`ServerSetup.store`).
    init(trustJSON: Data, grantJSON: Data, approved: [String]) {
        (self.trustJSON, self.grantJSON, self.approved) = (trustJSON, grantJSON, approved)
    }

    var trust: BaklavaTrust? { try? BaklavaTrust(SignedJSON(trustJSON)) }
    var runPermission: RunPermission? { try? RunPermission(SignedJSON(grantJSON)) }

    /// The permission, for the server's row.
    public struct Permission: Sendable, Equatable {
        public let expires: Date
        /// It approves changes, not only looks.
        public let approves: Bool
        /// The only actions it approves, by name; nil for all of them.
        public let workflows: [String]?
    }

    public var permission: Permission? {
        runPermission.map { Permission(expires: $0.expires, approves: $0.allows(.fix), workflows: $0.workflows) }
    }

    public func covers(server: String) -> Bool { runPermission?.covers(server: server) ?? false }

    /// Whether what is signed for one of the two could be taken by the other.
    public func isMistakable(for other: RunStore) -> Bool {
        guard let trust, let other = other.trust else { return false }
        return trust.isMistakable(for: other)
    }

    func check(_ permission: RunPermission, key: Data, now: Date) throws(RunProblem) {
        guard let trust else { throw .permissionNotTrusted }
        do {
            try permission.check(trust, now: now)
        } catch {
            throw error == .expired ? .permissionExpired : .permissionNotTrusted
        }
        guard permission.isHeld(by: key) else { throw .permissionForOtherKey }
    }

    func hasApproved(_ server: String, _ proposal: String) -> Bool { approved.contains("\(server)/\(proposal)") }

    /// This one in place of `old`, whose approved requests it takes over.
    public func replacing(_ old: RunStore?) -> RunStore {
        var store = self
        store.approved = old?.approved ?? []
        return store
    }

    /// Remembers that `review` was approved from here.
    public mutating func noteApproved(_ review: RunReview) {
        approved.append(review.id)
        // A proposal lasts minutes: these are only for a link opened again.
        if approved.count > 50 { approved.removeFirst(approved.count - 50) }
    }

    /// The one kept in `item`, a list for the sake of Peels that kept several.
    public static func read(_ item: any SecretItem) throws -> RunStore? {
        try item.read().flatMap { try JSONDecoder().decode([RunStore].self, from: $0).first }
    }

    public static func write(_ store: RunStore?, to item: any SecretItem) throws {
        guard let store else { return try item.delete() }
        try item.write(JSONEncoder().encode([store]))
    }

    /// The request `link` names, read from here and checked (`RunReview.load`);
    /// `draft` when it was made on this Mac.
    public func review(_ link: RunApprovalLink, key: Data?, draft: RunDraft? = nil) async throws(RunProblem) -> RunReview {
        try await RunReview.load(link, store: self, key: key) { path throws(RunProblem) in
            if let draft, path == draft.link.key { return draft.data }
            return try await get(path)
        }
    }

    /// Hands an approved request over; sending the same one again is harmless.
    public func send(_ request: SignedRequest) async throws(RunProblem) {
        try await put(request.key, request.data)
    }

    /// Leaves word that the person declined, for whoever asked. A hint: it
    /// stops nothing, so a store that does not take it is no trouble.
    public func decline(_ review: RunReview) async {
        let word = SignedJSON.object(["id": .string(review.link.proposal), "at": .string(RunReview.text(Date()))])
        try? await put("servers/\(review.server)/declined/\(review.link.proposal).json", word.canonical)
    }

    // MARK: The store's two calls

    /// The object at `key`, or nil when there is none.
    func get(_ key: String) async throws(RunProblem) -> Data? {
        let (status, data) = try await request("GET", key)
        switch status {
        case 200: return data
        case 404: return nil
        default: throw .storeFailed(status)
        }
    }

    func put(_ key: String, _ body: Data) async throws(RunProblem) {
        let (status, _) = try await request("PUT", key, body)
        guard status == 204 || status == 200 else { throw .storeFailed(status) }
    }

    private func request(_ method: String, _ key: String, _ body: Data? = nil) async throws(RunProblem) -> (Int, Data) {
        // No tunnel now: nobody is asked, least of all whoever has its old port.
        guard let door else { throw .storeFailed(nil) }
        do {
            return try await Web.requestStrut(method, door.url.appendingPathComponent("o/\(key)"), json: body, bearer: door.token,
                                              limit: SignedJSON.maxBytes, what: "the request", timeout: 15)
        } catch {
            throw .storeFailed(nil)
        }
    }
}
