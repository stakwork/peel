import Foundation

/// A link asking for an approval,
/// `peel://strut-run/approve?store=<url>&server=<name>&proposal=<id>`.
/// `store` is an address, or `private-server` for the person's own, whose
/// address a page never learns. It says only where to look: any page can open one, so nothing in it is ever
/// shown as what would be approved.
public struct RunApprovalLink: Sendable, Equatable {
    public let store: URL
    public let server: String
    public let proposal: String

    public init?(peelLink link: URL) {
        guard let values = PeelLink.values(link, host: "strut-run", path: "/approve", names: ["store", "server", "proposal"]),
              let store = values["store"].flatMap({ $0 == RunStore.privateName ? RunStore.privateServer : Seller.base($0) }), let server = values["server"], RunNames.isName(server),
              let proposal = values["proposal"], RunNames.isID(proposal) else { return nil }
        self.store = store
        self.server = server
        self.proposal = proposal
    }

    /// Whether `url` is meant for this screen at all, well formed or not.
    public static func isMeant(by url: URL) -> Bool {
        url.scheme?.lowercased() == "peel" && url.host?.lowercased() == "strut-run"
    }
}

/// A store this Peel approves requests from, as the person set it up: its
/// address and token, the organization whose signature counts there, and the
/// permission that organization gave this Peel's approval key. Only these
/// are ever asked or trusted; a link picks one, never adds or changes one.
/// Kept in `Profile.runStores`; never described with its token.
public struct RunStore: Codable, Sendable, Equatable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public let url: URL
    let token: String
    public let organization: String
    /// The organization's trust record and the permission, as JSON.
    let trustJSON: Data
    var grantJSON: Data?
    /// The last requests approved from here, `<server>/<id>`: not asked again.
    var approved: [String] = []
    /// Where the private server is now; never kept.
    private var door: Door?

    private enum CodingKeys: String, CodingKey { case url, token, organization, trustJSON, grantJSON, approved }

    /// The `url` of the person's private server (docs/server-tunnel.md), which
    /// has no address: it is wherever Peel's tunnel to it is.
    public static let privateServer = URL(string: "peel://\(privateName)")!
    static let privateName = "private-server"

    /// The private server through its tunnel: the port on this Mac, new each
    /// time, and the token of the code Peel connected with.
    public struct Door: Sendable, Equatable {
        public let url: URL
        let token: String

        public init?(port: Int, token: String) {
            guard let url = Seller.base("http://127.0.0.1:\(port)") else { return nil }
            self.url = url
            self.token = token
        }
    }

    public var id: URL { url }
    public var isPrivateServer: Bool { url == Self.privateServer }
    public var host: String {
        isPrivateServer ? String(localized: "Private server", table: "Shared") : Seller.host(of: url) ?? url.absoluteString
    }

    /// This store, reached through `door` if it is the private server.
    public func through(_ door: Door?) -> RunStore {
        var store = self
        store.door = isPrivateServer ? door : nil
        return store
    }

    public var description: String { "strut-run store at \(host)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["url": url]) }

    /// Reads what whoever runs the server hands out,
    /// `{ "store", "token", "trust" }`. Nil for anything else, an address
    /// Peel sends no token to, or an organization with a key it cannot check.
    public init?(setup text: String, allowsLoopback: Bool) {
        guard var fields = try? SignedFields(SignedJSON(Data(text.utf8))),
              let url = (try? fields.string("store")).flatMap(Seller.base), BoxLink.reachable(url, allowsLoopback: allowsLoopback),
              let token = try? fields.string("token"), token.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
              let trustJSON = try? fields.value("trust"), let trust = try? BaklavaTrust(trustJSON),
              (try? fields.done()) != nil else { return nil }
        self.url = url
        self.token = token
        organization = trust.organization
        self.trustJSON = trustJSON.canonical
    }

    /// Reads what whoever runs the person's private server hands out,
    /// `{ "trust", "permission" }`: nothing in it is secret, and where the
    /// server is Peel knows. Nil when it does not read as that.
    public init?(privateSetup text: String, key: Data, now: Date = Date()) throws(RunProblem) {
        guard var fields = try? SignedFields(SignedJSON(Data(text.utf8))),
              let trustJSON = try? fields.value("trust"), let trust = try? BaklavaTrust(trustJSON),
              let permission = try? fields.value("permission"), (try? fields.done()) != nil else { return nil }
        url = Self.privateServer
        token = ""
        organization = trust.organization
        self.trustJSON = trustJSON.canonical
        try add(permission: String(decoding: permission.canonical, as: UTF8.self), key: key, now: now)
    }

    var trust: BaklavaTrust? { try? BaklavaTrust(SignedJSON(trustJSON)) }
    var runPermission: RunPermission? { grantJSON.flatMap { try? RunPermission(SignedJSON($0)) } }

    /// The permission added here, for its row.
    public struct Permission: Sendable, Equatable {
        public let servers: [String]
        public let expires: Date
        /// It approves changes, not only looks.
        public let approves: Bool
    }

    public var permission: Permission? {
        runPermission.map { Permission(servers: $0.servers, expires: $0.expires, approves: $0.allows(.fix)) }
    }

    /// Keeps the permission in `text`, once it is this organization's, has
    /// not run out and is for `key` (this Peel's approval key).
    public mutating func add(permission text: String, key: Data, now: Date = Date()) throws(RunProblem) {
        guard let json = try? SignedJSON(Data(text.utf8)), json.isMessage,
              let permission = try? RunPermission(json) else { throw .permissionNotTrusted }
        try check(permission, key: key, now: now)
        grantJSON = json.canonical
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

    /// Remembers that `review` was approved from here.
    public mutating func noteApproved(_ review: RunReview) {
        approved.append(review.id)
        // A proposal lasts minutes: these are only for a link opened again.
        if approved.count > 50 { approved.removeFirst(approved.count - 50) }
    }

    /// The stores kept in `item`; none for none kept.
    public static func read(_ item: any SecretItem) throws -> [RunStore] {
        guard let data = try item.read() else { return [] }
        return try JSONDecoder().decode([RunStore].self, from: data)
    }

    public static func write(_ stores: [RunStore], to item: any SecretItem) throws {
        try stores.isEmpty ? item.delete() : item.write(JSONEncoder().encode(stores))
    }

    /// The request `link` names, read from here and checked (`RunReview.load`).
    public func review(_ link: RunApprovalLink, key: Data?) async throws(RunProblem) -> RunReview {
        try await RunReview.load(link, store: self, key: key) { path throws(RunProblem) in try await get(path) }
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
        guard !isPrivateServer || door != nil else { throw .storeFailed(nil) }
        let (url, token) = door.map { ($0.url, $0.token) } ?? (url, token)
        do {
            return try await Web.requestStrut(method, url.appendingPathComponent("o/\(key)"), json: body, bearer: token,
                                              limit: SignedJSON.maxBytes, what: "the request", timeout: 15)
        } catch {
            throw .storeFailed(nil)
        }
    }
}
