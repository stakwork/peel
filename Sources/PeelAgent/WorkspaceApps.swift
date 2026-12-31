import AgentKit
import Foundation
import PeelCore

// Apps on the Mac through Peel's own strut (PeelCore's `WorkspaceApp`). The
// person's own (the agent's builder publishes them there) are listed and
// shown by it (`GET /apps`, `?app=<name>`). Its read-through is a window
// onto a peer's, a linked Stadeum server put on it: its UI shows one app's
// page alone (`/?app=@<id>/<name>&solo=1`), framing the page and relaying
// its calls to the peer with the person's token. The token never leaves
// strut's peers file, and the page never talks to the peer itself.

extension AutomationsClient {
    /// The person's own apps, every one on this strut, in the order it
    /// lists them, each with the linked server it was added from; one that
    /// was says whether it keeps its data there.
    public func ownApps() async throws -> [WorkspaceApp] {
        let answer = try await call("GET", "apps", what: "your apps")
        let apps = try WorkspaceApp.listing(Data(answer.jsonString.utf8), peer: nil)
        // Unread, they are listed all the same, as the person's own.
        guard apps.contains(where: { $0.package != nil }),
              let packages = try? await call("GET", "packages?light=1", what: "your apps")["packages"]?.array else { return apps }
        let homes = Dictionary(packages.compactMap { package in
            package["package"]?.string.flatMap { name in package["home"]?["peer"]?.string.map { (name, $0) } }
        }, uniquingKeysWith: { first, _ in first })
        let installed = Set(packages.compactMap { $0["package"]?.string })
        var own: [WorkspaceApp] = []
        for app in apps {
            let home = app.package.flatMap { homes[$0] }
            // A strut from before #1491 says so on the app's own record alone.
            let shares = home == nil || app.shared ? app.shared : await sharesData(app.name)
            own.append(app.added(from: home, shared: shares, installed: app.package.map(installed.contains) == true))
        }
        return own
    }

    private func sharesData(_ name: String) async -> Bool {
        let record = try? await call("GET", "apps/\(Self.escaped(path: name))", what: "your apps")
        return record?["manifest"]?["data"]?["shared"] == .bool(true)
    }

    /// One of the person's own apps' versions and releases
    /// (`GET /apps/:name/versions`). Another strut's are its own to change.
    public func versions(of name: String) async throws -> AppVersions {
        let answer = try await call("GET", "apps/\(Self.escaped(path: name))/versions", what: "the app's versions")
        guard let versions = AppVersions(reply: Data(answer.jsonString.utf8)) else {
            throw PeelError("strut's reply named no live version.")
        }
        return versions
    }

    /// Changes what everyone who opens the person's own app `name` gets
    /// (`PUT /apps/:name/active`): strut takes the release and its lock.
    public func makeLive(_ name: String, _ target: AppLiveTarget) async throws {
        let body = AgentKit.JSONValue.object(target.body.mapValues { .string($0) })
        _ = try await call("PUT", "apps/\(Self.escaped(path: name))/active", body, what: "the app's live version")
    }
}

extension MemoryServer {
    /// strut's UI showing `app`'s page and nothing else, with this strut's
    /// key handed over as `?key=` (its UI keeps it for the tab and takes it
    /// out of the address), opened at the view `input` when there is one.
    /// Peel's own strut only. The address carries the key, so it is
    /// handed to the web view and never shown, logged or kept.
    public func page(of app: WorkspaceApp, version: String? = nil, input: String? = nil) -> URL? {
        // `name@vN`: that version rather than the one everyone opens.
        page("app", version.map { "\(app.id)@\($0)" } ?? app.id, input: input)
    }

    /// strut's UI showing a deliverable from the agent's DM alone, as for an
    /// app: a file through its viewer (`?artifact=`, stakwork/strut#314),
    /// an app's page (`?app=`, at the view `input`). A peer's is read
    /// through to it with the person's token, as an app is. Nil for one on
    /// a box, which opens there (`Boxes.page(showing:title:)`).
    public func page(showing handle: AgentArtifact.Handle, input: String? = nil) -> URL? {
        switch handle {
        case .file(let path): page("artifact", path)
        case .app(let app): page("app", app, input: input)
        case .box: nil
        }
    }

    /// Who Peel's own strut is told its pages are shown to: the person whose Mac this is. With a name, a page
    /// strut ships (Knowledge) acts as its viewer and reads what they may, the private Concept tree included.
    static let owner = "owner"

    private func page(_ name: String, _ value: String, input: String? = nil) -> URL? {
        StrutUI.page(on: base, key: key, actor: Self.owner, name, value, input: input)
    }

    /// strut's UI hosting another server's public app `name` (strut's
    /// remote mode, specs/API.md §17.9): only its sandboxed frame is the
    /// stranger's; the main frame stays this strut's UI, which the app
    /// wallet's handler answers (`StrutWallet`).
    public func page(public name: String, from seller: URL) -> URL? {
        StrutUI.page(on: base, key: key, "app", name, from: seller)
    }

    /// The stranger's public app a page of this strut's UI hosts, as its
    /// address names it; nil for any other page or address.
    public func remoteApp(_ url: URL) -> (seller: URL, name: String)? {
        serves(url) ? StrutUI.remote(url, in: uiFolder) : nil
    }

    /// The app a page of this strut's UI links to (`StrutAppLink`), from a
    /// page of the peer `peer`'s app or of one of this strut's own (nil);
    /// nil for a link to anything else, or anywhere else.
    public func appLink(_ url: URL, from peer: String?) -> StrutAppLink? {
        servesPage(url) ? StrutAppLink(url, folder: uiFolder, from: peer.map { .peer($0) } ?? .own) : nil
    }

    /// Whether `url` is this strut's UI itself, not a file it serves.
    public func servesPage(_ url: URL) -> Bool {
        serves(url) && StrutUI.isPage(url, in: uiFolder)
    }

    /// The path strut's UI is served at, with its `/`.
    private var uiFolder: String {
        let path = base.path(percentEncoded: true)
        return path.hasSuffix("/") ? path : path + "/"
    }

    /// Whether `url` is on this strut: same scheme, host and port.
    public func serves(_ url: URL) -> Bool {
        url.scheme?.lowercased() == base.scheme?.lowercased() && url.host?.lowercased() == base.host?.lowercased()
            && url.port == base.port
    }
}
