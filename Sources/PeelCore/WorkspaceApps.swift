import Foundation

// The apps Peel lists (strut's plans/apps.md §7.4; stakwork/strut#307 and
// #308). An app lives on a strut, with its grants, runs and data. The
// person's own are on the Mac's strut (the agent's builder publishes them
// there), listed and opened through it (PeelAgent's `ownApps`,
// `MemoryServer.page(of:)`). A linked Stadeum server's (a box,
// docs/box-apps.md) are read and opened on that server as its member, on
// the Mac and the iPhone alike (`Boxes.readApps`,
// `Boxes.page(of:app:title:)`). One on a peer of the Mac's strut opens
// through that strut, read through with the person's token (PeelAgent's
// `MemoryServer.page(of:)`).

/// An app on Peel's own strut, one a peer of that strut pinned as a tab, or
/// one on a linked Stadeum server.
public struct WorkspaceApp: Sendable, Hashable, Identifiable {
    /// The peer of Peel's strut it lives on: its id, which the person reads
    /// as `@<peer>`; nil for an app of the person's own, on Peel's strut, or
    /// a server's.
    public let peer: String?
    /// The linked Stadeum server it lives on (`BoxLink.url`); nil for a
    /// peer's or the person's own.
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
    /// The release held live (`r3`) while its strut holds one rather
    /// than following its latest version.
    public internal(set) var release: String? = nil
    /// Its newest version (`v9`), which is newer than `version` while a
    /// held app has one waiting to be made live.
    public internal(set) var newest: String? = nil
    /// Every version its strut keeps, newest first (`v9`, `v8`, …).
    public internal(set) var versions: [String] = []
    /// The warnings strut's monitor raised on its live version, about how
    /// its page uses the workspace (strut's `src/apps/monitor.ts`); 0 from
    /// a strut that does not count them.
    public internal(set) var problems = 0
    /// One strut ships and seeds on every server (`publisher: strut`:
    /// Knowledge, Jamie), on Peel's own strut: always its committed
    /// version, which strut will not hold, so it has no versions to manage.
    public internal(set) var builtIn = false
    /// Its data is kept on the server it came from, wherever it runs
    /// (strut's `data: { shared: true }`): one a linked server lists can
    /// run on this Mac (docs/box-apps.md, "Run on this Mac").
    public internal(set) var shared = false
    /// On Peel's own strut, the linked server it was added from and is kept
    /// up to date by, as that strut names it (`BoxLink.peerID`).
    public private(set) var home: String?
    /// On Peel's own strut, from a package installed there rather than made
    /// there: only one from a linked server (`home`) can be published back.
    public private(set) var isInstalled = false

    /// This app, added from the linked server `home`, its data kept there
    /// when it is `shared`; with no `home`, `installed` from anywhere else.
    public func added(from home: String?, shared: Bool, installed: Bool = false) -> WorkspaceApp {
        var app = self
        (app.home, app.shared, app.isInstalled) = (home, shared, installed || home != nil)
        return app
    }

    /// The package it is part of: the first two parts of a name of three or
    /// more (`acme/film/creator`), as strut reads one. Nil for an app in none.
    public var package: String? {
        let parts = name.split(separator: "/")
        return parts.count >= 3 ? parts.prefix(2).joined(separator: "/") : nil
    }

    /// Its key in Peel (Favorites, Recent): strut's `?app=` on Peel's own,
    /// `@<peer>/<name>` or the name alone for one of the person's own; for a
    /// server's, `box:<server>#<name>`, which neither can be (an app's name
    /// has no `:` or `#`, nor a server's address a `#`).
    public var id: String { box.map { Self.id(box: $0, name: name) } ?? Self.id(peer: peer, name: name) }
    public static func id(peer: String?, name: String) -> String { peer.map { "@\($0)/\(name)" } ?? name }
    public static func id(box: URL, name: String) -> String { "box:\(box.absoluteString)#\(name)" }

    /// One of the person's own, on Peel's strut: neither a peer's nor a server's.
    public var isOwn: Bool { peer == nil && box == nil }
}

extension WorkspaceApp {
    /// One entry of strut's `GET /apps`, as JSON; nil for a peer's not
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
            self.versions = AppVersions.newestFirst(versions.compactMap(\.string))
            newest = self.versions.first
        }
        shared = json["shared"] == .bool(true)
        if case .int(let count)? = json["warnings"] { problems = Int(clamping: max(count, 0)) }
    }

    /// The newest version, while one of the person's own apps is held at an
    /// older one: built, and waiting for them to make it live. Another
    /// strut's waiting versions are its own to make live.
    public var waiting: String? {
        guard isOwn, !builtIn, release != nil, let newest, let version, AppVersions.isNewer(newest, than: version) else { return nil }
        return newest
    }

    /// The versions newer than the live one, newest first: built, and not
    /// what everyone opens. A member may open one to try it before it is
    /// made live (`Boxes.page(of:app:title:version:)`); everyone else still
    /// opens `version`.
    public var newer: [String] {
        guard let version else { return [] }
        return versions.filter { AppVersions.isNewer($0, than: version) }
    }

    /// strut's apps that are no page but components other apps import, left
    /// out as strut's own list of a member's apps leaves them out
    /// (`LIBRARIES`, strut's web/src/page.ts).
    static let libraries: Set<String> = ["strut/views"]

    /// Whether its versions are the person's to manage: one of their own,
    /// not a peer's or a server's, nor one strut seeds.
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

    /// `apps` with the person's own first (A–Z), then the linked servers' (A–Z):
    /// what the person's own strut answers never waits behind another server.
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
