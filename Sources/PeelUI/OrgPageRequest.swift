import Foundation
import PeelCore

/// A server's page as Peel opens it (`Boxes.page`):
/// strut's UI there showing one thing alone, with the person's token for
/// the server. The token is handed over twice and never in an address: as the
/// first request's bearer, which a server's gate wants for the page itself,
/// and in the page's own storage before its script runs, where strut's UI keeps
/// the key it sends on every call (`handOver`). Never described with its token.
public struct OrgPageRequest: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public let id = UUID()
    /// strut's UI showing it alone; no credential in it.
    public let url: URL
    /// The person's token for the server: never shown, logged or kept.
    public let token: String
    /// The server's peer id.
    public let peer: String
    /// The server as the person reads it.
    public let workspace: String
    /// The app's or artifact's own title, when it has one: what a sheet
    /// shows before the server name. Not part of what makes two requests the same.
    public var title: String? = nil
    /// An app opened at a version that is not live (`Boxes.page(of:app:title:version:live:)`).
    public var preview: Preview? = nil

    /// An app's version opened before it is live: the person sees `shown`,
    /// everyone else `live`.
    public struct Preview: Sendable, Equatable {
        public let shown: String
        /// Nil when the server did not say.
        public let live: String?
    }

    public var description: String { "org page on \(workspace)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["workspace": workspace]) }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }

    /// `url`'s origin as a page reads it (`location.origin`).
    public var origin: String { Self.origin(of: url) ?? "" }

    /// `url`'s origin as a page reads it: the scheme, the host in lower
    /// case, and a port only when not the scheme's own.
    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let port = url.port.flatMap { ($0 == 443 && scheme == "https") || ($0 == 80 && scheme == "http") ? nil : $0 }
        return "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }

    /// The folder strut's UI is served from (`/`, or `/lab/`):
    /// `url`'s path, which `StrutUI.page` ends with its `/`.
    public var folder: String { url.path(percentEncoded: true) }

    /// Whether `other` is strut's: on `url`'s origin, in its UI's folder.
    public func serves(_ other: URL) -> Bool {
        Self.origin(of: other) == origin && other.path(percentEncoded: true).hasPrefix(folder)
    }

    /// The request that loads it: the token as its bearer.
    public var request: URLRequest { request(to: url) }

    /// The request that loads it again where the page went (`current`, its
    /// web view's address: strut keeps an app's view there), when that is
    /// still strut's UI: as `request`, the token its bearer. Nil anywhere
    /// else (a file opened in place).
    public func request(at current: URL?) -> URLRequest? {
        guard let current, serves(current), StrutUI.isPage(current, in: folder) else { return nil }
        return request(to: current)
    }

    /// The app a link names (`StrutAppLink`: strut's page alone hands a link
    /// to another app to its host), one of this server's own, when the page it
    /// came from (`current`) shows one of the server's apps: never from a file,
    /// whose links a model wrote and which is no app's. Nil for a
    /// link to anything else.
    public func appLink(_ other: URL, from current: URL?) -> StrutAppLink? {
        guard let current, shownApp(current) != nil, serves(other) else { return nil }
        return StrutAppLink(other, folder: folder, from: .org)
    }

    /// The server's app the page at `current` shows, as its address names it;
    /// nil for a file, or anything not this strut's UI.
    public func shownApp(_ current: URL) -> AgentArtifact.Handle? {
        serves(current) ? StrutAppLink(current, folder: folder, from: .org)?.app : nil
    }

    /// The request for `link`'s app alone on this server's strut, at the view
    /// it names, loaded as this page is.
    public func request(for link: StrutAppLink) -> URLRequest? {
        guard case .app(let app) = link.app, let there = StrutUI.page(on: url, "app", app, input: link.input) else { return nil }
        return request(to: there)
    }

    /// `link`'s app alone on this server's strut, at the view it names, as a
    /// page of its own loaded as this one is: Jamie's screen in a call
    /// (`Boxes.screen`).
    public func showing(_ link: StrutAppLink) -> OrgPageRequest? {
        guard case .app(let app) = link.app, let there = StrutUI.page(on: url, "app", app, input: link.input) else { return nil }
        return OrgPageRequest(url: there, token: token, peer: peer, workspace: workspace)
    }

    /// A file (`?artifact=`) or an app (`?app=`) of this strut's alone, as a
    /// page of its own loaded as this one is, named `title`: a box Jamie's
    /// deliverable in a tribe (`Boxes.page(showing:title:)`). Nil for any
    /// other handle.
    public func showing(_ shown: AgentArtifact.Handle, title: String) -> OrgPageRequest? {
        let there: URL?
        switch shown {
        case .file(let path): there = StrutUI.page(on: url, "artifact", path)
        case .app(let app): there = StrutUI.page(on: url, "app", app)
        case .box: there = nil
        }
        return there.map { OrgPageRequest(url: $0, token: token, peer: peer, workspace: workspace, title: title) }
    }

    /// A server's page (`OrgPage`: a file or an app, the hop naming the peer
    /// taken off) on this strut alone, named `title`: a linked server's
    /// deliverable from the agent's DM (`Boxes.page(on:showing:title:)`).
    public func showing(_ page: OrgPage, title: String) -> OrgPageRequest? {
        page.url(on: url).map { OrgPageRequest(url: $0, token: token, peer: peer, workspace: workspace, title: title) }
    }

    private func request(to target: URL) -> URLRequest {
        var request = URLRequest(url: target)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The script that hands the token to strut's UI (its `strut/apiKey`
    /// in `sessionStorage`), run before the page's own and only in its
    /// folder on the server's origin. The strings as JSON literals.
    public var handOver: String {
        let encoder = JSONEncoder()
        // No `/` escaped: the literals are a script's, never inside a tag.
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let literals = (try? encoder.encode([origin, folder, token])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return """
        (() => { const [origin, folder, key] = \(literals);
          if (location.origin === origin && location.pathname.startsWith(folder)) {
            try { sessionStorage.setItem("strut/apiKey", key); } catch (e) {} } })();
        """
    }
}

extension WorkspaceApp {
    /// Where it comes from, as the person reads it: a linked Stadeum server's
    /// short name (`BoxLink.title`, no `@`), a peer's `@<peer>`, or This Mac
    /// for one on Peel's own strut, the person's or one strut seeds.
    public var source: String {
        peer.map { "@\($0)" } ?? box.map { BoxLink.title(of: $0) } ?? Self.thisMac
    }
    /// What the person's own apps' place reads as: where they keep their
    /// wallet (`StrutWalletBridge`).
    public static let yours = String(localized: "Yours", table: "Shared")
    public static let thisMac = String(localized: "This Mac", table: "Shared")

    /// The tag after its name wherever it is listed or open (Apps' column,
    /// All apps, its header): where it comes from, for one that is not on
    /// this Mac; nil for one that is. Two apps of one name, one here and one
    /// on a server, tell apart by it.
    public var serverTag: String? { isOwn ? nil : source }

    /// Under its title and at its card's foot: `server · v14`, the
    /// source when asked (several sources listed).
    public func caption(showsSource: Bool) -> String? {
        let parts = [showsSource ? source : nil, version].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Whether a search for `query` finds it: in its title, what it is for,
    /// or where it comes from.
    public func matches(_ query: String) -> Bool {
        [title, about ?? "", source].contains { ChatSections.matches($0, query: query) }
    }

    /// The sources `apps` come from, as the person reads them: This Mac
    /// first when any is on Peel's own strut, then each peer's, then each
    /// linked server's name A–Z.
    public static func sources(of apps: [WorkspaceApp]) -> [String] {
        let peers = Set(apps.compactMap(\.peer)).sorted().map { "@\($0)" }
        let own = apps.contains(where: \.isOwn) ? [thisMac] : []
        let servers = Set(apps.filter { $0.box != nil }.map(\.source)).sorted()
        return own + peers + servers
    }

    /// `apps` from `source` (all when nil) that a search for `query` finds,
    /// in their order.
    public static func filter(_ apps: [WorkspaceApp], query: String, source: String?) -> [WorkspaceApp] {
        apps.filter { (source == nil || $0.source == source) && $0.matches(query) }
    }
}
