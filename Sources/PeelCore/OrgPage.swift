import Foundation

/// strut's UI showing one thing alone (`&solo=1`, strut's specs/API.md
/// §14.3): a file through its viewer (`?artifact=`) or an app's page
/// (`?app=`), at the UI's own address on a strut: `/`, or a host's mount
/// such as a swarm's `/lab/`.
public enum StrutUI {
    /// The page at `base` showing `value` as `name` (`artifact` or `app`)
    /// alone; with `key`, the strut's key handed over as `?key=` (Peel's own
    /// strut, on this Mac), and beside it `actor`, the person it is shown to; with `input`, an app opened at that view (strut's
    /// plans/apps.md §7.1, "Deep links"). Nil for a base that is not a URL's parts.
    /// With `from`, another strut server's public app `value`, which this
    /// UI hosts (strut's remote mode, its specs/API.md §17.9:
    /// `&public=1&from=<seller>`).
    public static func page(
        on base: URL, key: String? = nil, actor: String? = nil, _ name: String, _ value: String, input: String? = nil,
        from seller: URL? = nil
    ) -> URL? {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        // The UI's folder with its `/`: without it the host redirects, and a
        // web view does not carry a request's credential across a redirect.
        let path = parts.percentEncodedPath
        parts.percentEncodedPath = path.hasSuffix("/") ? path : path + "/"
        // `actor`: who the key's holder says the page is shown to (strut's UI sends it with the key).
        let owner = key == nil ? nil : actor
        parts.percentEncodedQuery = (key.map { "key=\(encoded($0))&" } ?? "") + (owner.map { "actor=\(encoded($0))&" } ?? "")
            + "\(name)=\(encoded(value))"
            + (input.map { "&input=\(encoded($0))" } ?? "")
            + (seller.map { "&public=1&from=\(encoded($0.absoluteString))" } ?? "") + "&solo=1"
        parts.fragment = nil
        return parts.url
    }

    /// The stranger's public app a page of this UI (in its `folder`) hosts,
    /// as its address names it (`page(…, from:)`): the seller as strut names
    /// one (`Seller.base`) and the app. Nil for any other page, and for an
    /// address strut and Peel could each read their own way (a value given
    /// twice, a seller strut would not open, an app name it would refuse).
    public static func remote(_ url: URL, in folder: String) -> (seller: URL, name: String)? {
        guard isPage(url, in: folder), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        // Each given once: one given twice is no page.
        func one(_ name: String) -> String? {
            let found = items.filter { $0.name == name }
            return found.count == 1 ? found[0].value : nil
        }
        guard one("public") == "1", let from = one("from"), let app = one("app"), AgentArtifact.Handle.isAppName(app),
              let seller = Seller.base(from) else { return nil }
        return (seller, app)
    }

    /// Whether `url` names a public app of another server (`public` or
    /// `from` in its query): never an app of this strut's own.
    static func namesRemote(_ url: URL) -> Bool {
        (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains { $0.name == "public" || $0.name == "from" }
    }

    /// `page`, the same page at the view `input` (nil: the app's first),
    /// everything else in its address kept as it is.
    public static func page(_ page: URL, input: String?) -> URL {
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return page }
        var items = (parts.percentEncodedQuery ?? "").split(separator: "&").map(String.init).filter { !$0.hasPrefix("input=") }
        if let input {
            // Beside the app it opens, where `page(on:)` puts it.
            let at = items.firstIndex { $0.hasPrefix("app=") }.map { $0 + 1 } ?? items.endIndex
            items.insert("input=\(encoded(input))", at: at)
        }
        parts.percentEncodedQuery = items.joined(separator: "&")
        return parts.url ?? page
    }

    /// Whether `url` is strut's UI itself, in its `folder` (the path it is
    /// served at, with its `/`), rather than a file the strut serves.
    public static func isPage(_ url: URL, in folder: String) -> Bool {
        guard let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return false }
        return (path.hasSuffix("/") ? path : path + "/") == folder
    }

    /// Only unreserved characters left as they are: `+` would read as a
    /// space to strut's UI (`URLSearchParams`).
    private static func encoded(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}

/// A link to an app that a page in strut's UI opens (strut's plans/apps.md
/// §7.1, "Deep links"; the kit's `appLink`): `?app=<key>&input=<the app's
/// own query>` on that UI's address. strut's page alone follows one to
/// itself in place, and hands one to another app to its host, which is
/// Peel: as a new window, after the person's click in the page. The input
/// is the app's, carried whole and never read here.
public struct StrutAppLink: Sendable, Equatable {
    /// The app as a deliverable names one: `<name>`, or `@<id>/<name>` for
    /// an org's, perhaps with `@vN`.
    public let app: AgentArtifact.Handle
    /// What it opens with; nil for its first view.
    public let input: String?

    /// The longest input followed, in bytes: a view's address, not a document.
    static let longestInput = 2_048

    public init(app: AgentArtifact.Handle, input: String?) {
        self.app = app
        self.input = input
    }

    /// Where the page that links lives, which says what its names mean: a
    /// page names apps where it lives (strut's `peerAppLink`), and an app on
    /// an org's own peer is that org's to open, never Peel's.
    public enum Source: Sendable, Equatable {
        /// An app of Peel's own strut: a name as written (`@<id>/<name>`
        /// for an org's, through the read-through).
        case own
        /// An org's app read through Peel's strut: a bare name is that
        /// org's; one of its own peers' is no link.
        case peer(String)
        /// An app on the org's own strut (the iPhone): its own apps only.
        case org
    }

    /// The app link `url` is: strut's UI in its `folder` (the path the UI is
    /// served at, with its `/`) naming an app by `?app=`, read from a page
    /// of `source`. Nil for a link to anything else (a run, a job, a file),
    /// an app name strut would refuse, an input past `longestInput`, and an
    /// `app` or `input` given twice or that does not decode: strut and Peel
    /// would each read such a link their own way.
    public init?(_ url: URL, folder: String, from source: Source) {
        // Another server's public app is never one of this strut's own (`StrutUI.remote`).
        guard StrutUI.isPage(url, in: folder), !StrutUI.namesRemote(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        // As strut's UI reads its address (`URLSearchParams`): `+` is a space.
        func decoded(_ part: Substring) -> String? { part.replacingOccurrences(of: "+", with: " ").removingPercentEncoding }
        var app: String?
        var input: String?
        for item in (parts.percentEncodedQuery ?? "").split(separator: "&") {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = decoded(pair[0]), name == "app" || name == "input" else { continue }
            guard let value = decoded(pair.count > 1 ? pair[1] : ""), (name == "app" ? app : input) == nil else { return nil }
            if name == "app" { app = value } else { input = value }
        }
        guard let key = app, !key.isEmpty else { return nil }
        if input?.isEmpty == true { input = nil }
        guard (input?.utf8.count ?? 0) <= Self.longestInput else { return nil }
        let named: String
        switch source {
        case .own:
            named = key
        case .peer(let peer):
            guard !key.hasPrefix("@") else { return nil }
            named = "@\(peer)/\(key)"
        case .org:
            guard !key.hasPrefix("@") else { return nil }
            named = key
        }
        guard let handle = AgentArtifact.Handle(app: named) else { return nil }
        self.init(app: handle, input: input)
    }
}

/// A deliverable from the agent's DM as a device with no strut of its own
/// opens it (the iPhone; strut's specs/DESKTOP.md, "A device with no strut
/// of its own"): on its org's own strut, through that strut's UI showing it
/// alone, with the person's token for the org (`HivePeer`).
public struct OrgPage: Sendable, Equatable {
    /// The org: its peer id, which the person reads as `@<id>`.
    public let peer: String
    /// strut's UI query naming it there: `artifact` (a file) or `app`.
    public let query: String
    /// The file's path or the app's name on the org's strut.
    public let value: String

    init(peer: String, query: String, value: String) {
        self.peer = peer
        self.query = query
        self.value = value
    }

    /// A workspace's app, by its name on its own strut.
    public static func app(_ name: String, on peer: String) -> OrgPage {
        OrgPage(peer: peer, query: "app", value: name)
    }

    /// The app a link to Hive's page for it names (`WorkspaceApp.shareLink`):
    /// https on Hive's own host and port, no userinfo, and exactly
    /// `/w/<slug>/apps/<name>`, the slug a peer id and the name one strut
    /// takes. Its query and fragment are ignored. Nil for anything else
    /// (http, another or a lookalike host, an empty, dotted or version
    /// segment, an encoded `/`, trailing junk): the link is only ever a name,
    /// never a way in; the person's own pairing decides whether it opens.
    public static func hiveApp(_ url: URL, hive: URL = HiveClient.production) -> OrgPage? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = parts.host?.lowercased(), host == hive.host?.lowercased(),
              parts.scheme?.lowercased() == "https", parts.port == nil,
              parts.user == nil, parts.password == nil else { return nil }
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count >= 5, segments[0].isEmpty, segments[1] == "w", segments[3] == "apps" else { return nil }
        var decoded: [String] = []
        for segment in segments.dropFirst(2) {
            guard let text = segment.removingPercentEncoding, !text.contains("/") else { return nil }
            decoded.append(text)
        }
        let slug = decoded[0], name = decoded.dropFirst(2).joined(separator: "/")
        guard AgentArtifact.Handle.isPeerID(slug), AgentArtifact.Handle.isAppName(name) else { return nil }
        return .app(name, on: slug)
    }

    /// The page on the org's strut whose UI is at `base` (its peer record's `baseUrl`).
    public func url(on base: URL) -> URL? {
        StrutUI.page(on: base, query, value)
    }
}

extension AgentArtifact.Handle {
    /// Where this opens on its org's own strut. A handle names a deliverable
    /// as the brain's strut reads it through (`/peers/<org>/…`,
    /// `@<org>/<name>`), so that first hop comes off; a second one stays,
    /// for the org's own read-through. Nil for one of the brain's own strut,
    /// which only the brain can reach.
    public var onOrg: OrgPage? {
        guard let peer else { return nil }
        switch self {
        case .file(let path):
            // What follows `/peers/<org>`, starting with its `/`.
            return OrgPage(peer: peer, query: "artifact", value: String(path.dropFirst("/peers/".count + peer.count)))
        case .app(let app):
            // What follows `@<org>/`.
            return OrgPage(peer: peer, query: "app", value: String(app.dropFirst(peer.count + 2)))
        case .box:
            return nil
        }
    }

    /// The box among `links` this opens on: the one linked at exactly the
    /// address its post named (docs/hive-tribes.md, "From a box"). Nil for
    /// a handle on no box, or on a box not linked here: anyone in a tribe
    /// can name any box, and only a linked box's own address gets its token.
    public func link(in links: [BoxLink]) -> BoxLink? {
        guard let box else { return nil }
        return links.first { $0.url.absoluteString == box.absoluteString }
    }

    /// strut's UI on `link`'s box showing it alone: a file by `?artifact=`,
    /// an app by `?app=`. Nil unless it is on exactly that box (`link(in:)`).
    public func page(on link: BoxLink) -> URL? {
        guard case .box(_, let shown) = self, self.link(in: [link]) != nil else { return nil }
        switch shown {
        case .file(let path): return StrutUI.page(on: link.url, "artifact", path)
        case .app(let app): return StrutUI.page(on: link.url, "app", app)
        case .box: return nil
        }
    }

    /// What a card on a box not linked here says, by its host:
    /// "strut.acme.com isn't linked here". Nil for one on no box.
    public var notLinked: String? {
        guard let box else { return nil }
        let host = TextLine.clean(Seller.host(of: box) ?? box.absoluteString, max: 80)
        return String(localized: "\(host) isn't linked here", table: "Shared")
    }
}
