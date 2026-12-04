import Foundation

// A Stadeum workspace's apps (strut's plans/apps.md §7.4; stakwork/strut#307
// and #308). An app lives on its workspace's strut, with its grants, runs and
// data. The Mac lists and opens one through its own strut, which reads
// through to the workspace with the person's token (PeelAgent's
// `pinnedApps(of:)`, `MemoryServer.page(of:)`); the iPhone, which has no
// strut, reads and opens it on the workspace's own strut with that token
// (`pinned(on:)`, `Stadeum.opening(_:)`; strut's specs/DESKTOP.md, "A device
// with no strut of its own"). Apps on the Mac's own strut, the person's (the
// agent's builder publishes them there), are listed the same way, without a
// peer. So are a linked Stadeum server's (a box, docs/box-apps.md), read and
// opened on that server as its member, never through Stadeum.

/// An app a Stadeum workspace pinned as a tab, one on Peel's own strut, or
/// one on a linked Stadeum server.
public struct WorkspaceApp: Sendable, Hashable, Identifiable {
    /// The workspace: its peer id, which the person reads as `@<peer>`; nil
    /// for an app of the person's own, on Peel's strut, or a server's.
    public let peer: String?
    /// The linked Stadeum server it lives on (`BoxLink.url`); nil for a
    /// workspace's or the person's own.
    public internal(set) var box: URL? = nil
    /// The app's name on the strut it lives on; a package prefix keeps its `/`.
    public let name: String
    /// What the person reads: its title, or its name.
    public let title: String
    /// What the app is for, in its own words.
    public let about: String?
    /// Its manifest's icon: a lucide name (`flask-conical`), or nil.
    public internal(set) var icon: String? = nil
    /// The version its strut serves (`v14`).
    public internal(set) var version: String? = nil
    /// The release held live (`r3`) while the workspace holds one rather
    /// than following its latest version.
    public internal(set) var release: String? = nil
    /// Its newest version (`v9`), which is newer than `version` while a
    /// held app has one waiting to be made live.
    public internal(set) var newest: String? = nil
    /// The warnings strut's monitor raised on its live version, about how
    /// its page uses the workspace (strut's `src/apps/monitor.ts`); 0 from
    /// a strut that does not count them.
    public internal(set) var problems = 0
    /// One strut ships and seeds on every server (`publisher: strut`:
    /// Knowledge, Jamie), on Peel's own strut: always its committed
    /// version, which strut will not hold, so it has no versions to manage.
    public internal(set) var builtIn = false
    /// Shown from what was kept of a pinned app (`PinnedAppRecord`) until its
    /// workspace answers: it may have been renamed, updated or removed since.
    public internal(set) var refreshing = false

    /// Its key in Peel (Favorites, Recent): strut's `?app=` on Peel's own,
    /// `@<peer>/<name>` or the name alone for one of the person's own; for a
    /// server's, `box:<server>#<name>`, which neither can be (an app's name
    /// has no `:` or `#`, nor a server's address a `#`).
    public var id: String { box.map { Self.id(box: $0, name: name) } ?? Self.id(peer: peer, name: name) }
    public static func id(peer: String?, name: String) -> String { peer.map { "@\($0)/\(name)" } ?? name }
    public static func id(box: URL, name: String) -> String { "box:\(box.absoluteString)#\(name)" }

    /// One of the person's own, on Peel's strut: neither a workspace's nor a server's.
    public var isOwn: Bool { peer == nil && box == nil }

    /// The link Share copies: Hive's page for the app, `/w/<peer>/apps/<name>`
    /// (the peer id is the workspace's slug there), each `/`-separated
    /// segment of the name percent-encoded. It holds no token and grants
    /// nothing: whoever opens it in Peel gets the app only if that
    /// workspace is already paired there (`OrgPage.hiveApp`). Nil for an
    /// app of the person's own, on their own strut: it has no workspace.
    public func shareLink(hive: URL = HiveClient.production) -> URL? {
        guard let peer, !name.isEmpty else { return nil }
        let segment = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let path = name.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: segment) ?? "" }
            .joined(separator: "/")
        var base = hive.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: "\(base)/w/\(peer.addingPercentEncoding(withAllowedCharacters: segment) ?? "")/apps/\(path)")
    }
}

extension WorkspaceApp {
    /// One entry of strut's `GET /apps`, as JSON; nil for a workspace's not
    /// pinned as a tab, for a library strut seeds on Peel's own
    /// (`strut/views`, components other apps import, no page to open), or
    /// with a name strut would not have given it.
    public init?(peer: String?, entry: Data) {
        guard let entry = try? JSONDecoder().decode(JSONValue.self, from: entry) else { return nil }
        self.init(peer: peer, value: entry)
    }

    init?(peer: String?, value: JSONValue) {
        self.init(peer: peer, box: nil, value: value)
    }

    /// One entry of a linked server's `GET /apps`, as its member reads it:
    /// every app the server lists to a member, pinned as a tab or not, as its
    /// own member page lists them (strut's `memberApps`), but a library.
    init?(box: URL, value: JSONValue) {
        self.init(peer: nil, box: box, value: value)
    }

    private init?(peer: String?, box: URL?, value: JSONValue) {
        guard case .object(let json) = value else { return nil }
        let listed = peer == nil || json["pinned"] == .bool(true)
        guard listed, let name = json["name"]?.string, AgentArtifact.Handle.isAppName(name),
              peer != nil || !Self.libraries.contains(name) else { return nil }
        self.peer = peer
        self.box = box
        self.name = name
        // A server's own (Jamie, Knowledge) are that server's, listed under it.
        builtIn = peer == nil && box == nil && json["publisher"]?.string == "strut"
        let title = TextLine.clean(json["title"]?.string ?? "", max: TextLine.maxName)
        self.title = title.isEmpty ? name : title
        let about = TextLine.clean(json["description"]?.string ?? "", max: 400)
        self.about = about.isEmpty ? nil : about
        // strut's own words, shown as text (the icon only ever looked up
        // in Peel's table): cleaned as a name is, none when empty.
        func text(_ value: JSONValue?) -> String? {
            let text = TextLine.clean(value?.string ?? "", max: 64)
            return text.isEmpty ? nil : text
        }
        icon = text(json["icon"])
        version = text(json["activeVersion"])
        release = text(json["live"])
        if case .array(let versions)? = json["versions"] {
            newest = AppVersions.newestFirst(versions.compactMap(\.string)).first
        }
        if case .int(let count)? = json["warnings"] { problems = Int(clamping: max(count, 0)) }
    }

    /// The newest version, while one of the person's own apps is held at an
    /// older one: built, and waiting for them to make it live. A
    /// workspace's waiting versions are its own to make live.
    public var waiting: String? {
        guard isOwn, !builtIn, release != nil, let newest, let version, AppVersions.isNewer(newest, than: version) else { return nil }
        return newest
    }

    /// strut's apps that are no page but components other apps import, left
    /// out as strut's own list of a member's apps leaves them out
    /// (`LIBRARIES`, strut's web/src/page.ts).
    static let libraries: Set<String> = ["strut/views"]

    /// Whether its versions are the person's to manage: one of their own,
    /// not a workspace's or a server's, nor one strut seeds.
    public var hasVersions: Bool { isOwn && !builtIn }

    /// The apps in strut's `GET /apps` answer (`{ apps: [...] }`), in its
    /// order, as `init(peer:entry:)` keeps them.
    public static func listing(_ answer: Data, peer: String?) throws -> [WorkspaceApp] {
        try entries(answer).compactMap { WorkspaceApp(peer: peer, value: $0) }
    }

    /// The apps in a linked server's `GET /apps` answer, in its order, as
    /// `init(box:value:)` keeps them.
    public static func listing(_ answer: Data, box: URL) throws -> [WorkspaceApp] {
        try entries(answer).compactMap { WorkspaceApp(box: box, value: $0) }
    }

    private static func entries(_ answer: Data) throws -> [JSONValue] {
        guard case .object(let json) = try JSONDecoder().decode(JSONValue.self, from: answer),
              case .array(let apps)? = json["apps"] else { return [] }
        return apps
    }

    /// The apps `peer` pinned as tabs, read on its own strut with the
    /// person's token: the iPhone's way, which has no strut to read through.
    public static func pinned(on peer: StadeumPeer) async throws -> [WorkspaceApp] {
        // `pinned=1`: a strut that knows it lists only the pinned apps; an older one lists all and `listing` filters.
        guard var address = URLComponents(url: try peer.strut.appending(path: "apps"), resolvingAgainstBaseURL: false) else {
            throw PeelError("\(peer.name)'s address cannot be read.")
        }
        address.queryItems = [URLQueryItem(name: "pinned", value: "1")]
        guard let url = address.url else { throw PeelError("\(peer.name)'s address cannot be read.") }
        let (status, data) = try await Web.requestStrut("GET", url, bearer: peer.token,
                                                        limit: 2 * 1024 * 1024, what: "\(peer.name)'s apps", timeout: 30)
        // The status travels with the failure: 401, 403 and 404 mean access is lost (`AppsReadFailure`).
        guard status == 200 else { throw AppsReadFailure(status: status) }
        return try listing(data, peer: peer.id)
    }

    /// `apps` with the person's own first (A–Z), then the workspaces' (A–Z),
    /// then the linked servers' (A–Z): what the person's own strut answers
    /// never waits behind a workspace.
    public static func ownFirst(_ apps: [WorkspaceApp]) -> [WorkspaceApp] {
        let sorted = byTitle(apps)
        return sorted.filter(\.isOwn) + sorted.filter { $0.peer != nil } + sorted.filter { $0.box != nil }
    }

    /// `apps` A–Z by title, as they are listed.
    public static func byTitle(_ apps: [WorkspaceApp]) -> [WorkspaceApp] {
        apps.sorted {
            switch $0.title.localizedStandardCompare($1.title) {
            case .orderedAscending: true
            case .orderedDescending: false
            // One title in two places: always the same way round.
            case .orderedSame: $0.id < $1.id
            }
        }
    }
}
