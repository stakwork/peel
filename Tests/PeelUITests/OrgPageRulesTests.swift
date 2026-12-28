import Foundation
import Testing
#if canImport(WebKit)
import WebKit
#endif
@testable import PeelCore
@testable import PeelUI

/// What an org page's sheet may download, what it saves a download as, and
/// how the apps on the iPhone are searched and filtered.
struct OrgPageRulesTests {
    /// A public site's sign-in lives in its own store, found again on the
    /// next open of any page there, and never another site's.
    @Test func aPublicSiteKeepsOneStoreOfItsOwn() throws {
        func store(_ address: String) throws -> UUID {
            let url = try #require(URL(string: address))
            return PublicPage(try #require(PublicAppLink(url))).storeIdentifier
        }
        let worker = try store("https://strut.stadeum1.sphinx.chat/?app=strut/worker&solo=1&public=1")
        #expect(try store("https://strut.stadeum1.sphinx.chat/?app=strut/worker&solo=1&public=1") == worker)
        #expect(try store("https://STRUT.stadeum1.sphinx.chat:443/?app=other&public=1") == worker)
        #expect(try store("https://strut.stadeum2.sphinx.chat/?app=strut/worker&solo=1&public=1") != worker)
        #expect(try store("https://strut.stadeum1.sphinx.chat:8443/?app=strut/worker&solo=1&public=1") != worker)
        // A name-based UUID, version 5, RFC 9562's variant.
        #expect(worker.uuid.6 >> 4 == 5)
        #expect(worker.uuid.8 >> 6 == 0b10)
    }

    @Test func onlyStrutsOwnMainFramePageMayDownload() {
        #expect(OrgPageRules.mayDownload(isMainFrame: true, sourceIsMainFrame: true, served: true))
        // A frame in the page holds what the org or an agent wrote.
        #expect(!OrgPageRules.mayDownload(isMainFrame: false, sourceIsMainFrame: true, served: true))
        #expect(!OrgPageRules.mayDownload(isMainFrame: true, sourceIsMainFrame: false, served: true))
        #expect(!OrgPageRules.mayDownload(isMainFrame: false, sourceIsMainFrame: false, served: true))
        // A foreign host.
        #expect(!OrgPageRules.mayDownload(isMainFrame: true, sourceIsMainFrame: true, served: false))
    }

    @Test func aDownloadServedByTheOrgsStrutIsTheOnlyOneAllowed() throws {
        let page = OrgPageRequest(url: try #require(URL(string: "https://acme.sphinx.chat/lab/?app=x&solo=1")),
                                  token: "t", peer: "acme", workspace: "Acme")
        let own = try #require(URL(string: "https://acme.sphinx.chat/lab/files/a.zip"))
        let foreign = try #require(URL(string: "https://evil.example/lab/files/a.zip"))
        #expect(OrgPageRules.mayDownload(isMainFrame: true, sourceIsMainFrame: true, served: page.serves(own)))
        #expect(!OrgPageRules.mayDownload(isMainFrame: true, sourceIsMainFrame: true, served: page.serves(foreign)))
        #expect(!OrgPageRules.mayDownload(isMainFrame: false, sourceIsMainFrame: false, served: page.serves(own)))
    }

    /// The side panel's page of the web is told from strut's own frames, an
    /// app's and a file's: only it goes on in its frame.
    @Test func onlyAnotherSitesFrameIsAPageOfTheWeb() {
        func isWeb(_ scheme: String, _ host: String, _ port: Int = 0, in page: String?) -> Bool {
            OrgPageRules.isWeb(frame: PageMedia.origin(scheme: scheme, host: host, port: port), in: page.flatMap(URL.init(string:)))
        }
        let box = "https://acme.sphinx.chat/lab/?app=strut/jamie", mac = "http://127.0.0.1:53211/?app=strut/jamie"
        #expect(isWeb("https", "example.com", in: box) && isWeb("http", "example.com", in: mac))
        // Another server on this Mac is a site of its own.
        #expect(isWeb("http", "127.0.0.1", 3000, in: mac) && isWeb("http", "acme.sphinx.chat", in: box))
        // strut's own frame: a PDF it shows.
        #expect(!isWeb("https", "acme.sphinx.chat", in: box) && !isWeb("https", "ACME.sphinx.chat", 443, in: box))
        #expect(!isWeb("http", "127.0.0.1", 53211, in: mac))
        // An app's frame, or a file's, is sandboxed: no origin.
        #expect(!isWeb("", "", in: box) && !isWeb("null", "", in: box) && !isWeb("file", "", in: box) && !isWeb("ftp", "example.com", in: box))
        #expect(!isWeb("https", "example.com", in: nil))
    }

    @Test(arguments: [
        ("report.pdf", "report.pdf"),
        ("../../etc/passwd", "passwd"),
        ("a/b/c.txt", "c.txt"),
        ("..\\..\\win.ini", "win.ini"),
        ("dir/", "dir"),
        ("..", "download"),
        (".", "download"),
        ("", "download"),
        ("/", "download"),
        ("   ", "download"),
        ("../", "download"),
        ("nul\u{0}.txt", "nul.txt"),
    ])
    func aSuggestedNameStaysInItsFolder(suggested: String, saved: String) {
        #expect(OrgPageRules.filename(suggested) == saved)
    }

    @Test func aFailingStatusSaysWhy() {
        #expect(OrgPageRules.failure(status: 200) == nil && OrgPageRules.failure(status: 304) == nil)
        #expect(OrgPageRules.failure(status: 404)?.contains("404") == true)
        #expect(OrgPageRules.failure(status: 401)?.contains("401") == true)
        #expect(OrgPageRules.failure(status: 503)?.contains("503") == true)
        #expect(OrgPageRules.failure(status: 418)?.contains("418") == true)
    }

    private let apps = [
        WorkspaceApp(peer: "globex", name: "board", title: "Board", about: "Kanban for the team"),
        WorkspaceApp(peer: nil, name: "mine", title: "Mine", about: nil),
        WorkspaceApp(peer: "acme", name: "ledger", title: "Ledger", about: "Books"),
        WorkspaceApp(peer: "acme", name: "notes", title: "Notes", about: nil),
    ]

    @Test func sourcesListThisMacThenWorkspacesAToZ() throws {
        #expect(WorkspaceApp.sources(of: apps) == ["This Mac", "@acme", "@globex"])
        // One strut seeds is on this Mac too, untagged, and found by that word.
        let knowledge = try #require(WorkspaceApp(peer: nil, entry: Data(#"{"name":"strut/knowledge","title":"Knowledge","publisher":"strut"}"#.utf8)))
        #expect(knowledge.source == "This Mac" && knowledge.serverTag == nil)
        #expect(WorkspaceApp.sources(of: [knowledge] + apps) == ["This Mac", "@acme", "@globex"])
        #expect(WorkspaceApp.sources(of: [knowledge]) == ["This Mac"])
        #expect(WorkspaceApp.filter([knowledge], query: "mac", source: nil).map(\.name) == ["strut/knowledge"])
        #expect(apps.map(\.serverTag) == ["@globex", nil, "@acme", "@acme"])
        #expect(WorkspaceApp.sources(of: apps.filter { $0.peer != nil }) == ["@acme", "@globex"])
        #expect(WorkspaceApp.sources(of: []) == [])
    }

    /// A linked Stadeum server's app (docs/box-apps.md) is never taken for
    /// one of the person's own or a peer's: not built in, no versions to
    /// manage on Peel's strut, its own key and destination, and listed
    /// after both under the server's name.
    @Test func aServersAppIsNeitherYoursNorAWorkspaces() throws {
        let server = try #require(URL(string: "https://peel.stakwork.ai"))
        let listing = #"{"apps":[{"name":"board","title":"Board","publisher":"strut","activeVersion":"v7","versions":["v7","v9"],"live":"r3"},"#
            + #"{"name":"strut/views","title":"Views","publisher":"strut"}]}"#
        let theirs = try #require(try WorkspaceApp.listing(Data(listing.utf8), box: server).first)
        #expect(try WorkspaceApp.listing(Data(listing.utf8), box: server).count == 1)
        #expect(!theirs.isOwn && !theirs.builtIn && !theirs.hasVersions && theirs.waiting == nil)
        #expect(theirs.source == "peel" && theirs.serverTag == "peel")
        let hives = WorkspaceApp(peer: "hive", name: "board", title: "Board", about: nil)
        let mine = WorkspaceApp(peer: nil, name: "board", title: "Board", about: nil)
        #expect(Set([theirs.id, hives.id, mine.id]).count == 3)
        #expect(WorkspaceApp.ownFirst([theirs, hives, mine]).map(\.source) == ["This Mac", "@hive", "peel"])
        #expect(WorkspaceApp.sources(of: [theirs, hives, mine]) == ["This Mac", "@hive", "peel"])
        #expect(AppModel.Destination.showing(theirs) == .boxApp(box: server, name: "board"))
        #expect(AppModel.Destination.showing(hives) == .app(peer: "hive", name: "board"))
    }

    /// A server's app lists the versions newer than its live one, newest
    /// first, for a member to open before they are live; none past the
    /// live one, and none from a listing without versions.
    @Test func aServersAppListsTheVersionsNewerThanLive() throws {
        let server = try #require(URL(string: "https://peel.stakwork.ai"))
        let listing = #"{"apps":[{"name":"board","title":"Board","activeVersion":"v51","versions":["v9","v50","v51","v52","v53","bad"],"live":"r3"},"#
            + #"{"name":"notes","title":"Notes","activeVersion":"v4","versions":["v3","v4"]},{"name":"plain","title":"Plain","activeVersion":"v1"}]}"#
        let apps = try WorkspaceApp.listing(Data(listing.utf8), box: server)
        #expect(apps.map(\.newer) == [["v53", "v52"], [], []])
        #expect(apps[0].versions == ["v53", "v52", "v51", "v50", "v9"])
        #expect(AppVersions.isLabel("v52") && !AppVersions.isLabel("v-1") && !AppVersions.isLabel("v") && !AppVersions.isLabel("52"))
    }

    /// The person's own apps come first, then each other source's, each A to Z.
    @Test func theOwnAppsComeFirstThenEachSourcesAToZ() {
        func app(_ peer: String?, _ name: String) -> WorkspaceApp { WorkspaceApp(peer: peer, name: name, title: name, about: nil) }
        let listed = WorkspaceApp.ownFirst([app("acme", "alpha"), app(nil, "zed"), app("acme", "beta"), app(nil, "mine")])
        #expect(listed.map(\.id) == ["mine", "zed", "@acme/alpha", "@acme/beta"])
    }

    @Test func appsAreFilteredByQueryAndBySource() {
        #expect(WorkspaceApp.filter(apps, query: "", source: nil).map(\.name) == ["board", "mine", "ledger", "notes"])
        // Title, what it is for, and where it comes from.
        #expect(WorkspaceApp.filter(apps, query: "led", source: nil).map(\.name) == ["ledger"])
        #expect(WorkspaceApp.filter(apps, query: "kanban", source: nil).map(\.name) == ["board"])
        #expect(WorkspaceApp.filter(apps, query: "acme", source: nil).map(\.name) == ["ledger", "notes"])
        #expect(WorkspaceApp.filter(apps, query: "", source: "@acme").map(\.name) == ["ledger", "notes"])
        #expect(WorkspaceApp.filter(apps, query: "not", source: "@acme").map(\.name) == ["notes"])
        #expect(WorkspaceApp.filter(apps, query: "", source: "This Mac").map(\.name) == ["mine"])
        #expect(WorkspaceApp.filter(apps, query: "board", source: "@acme").isEmpty)
        #expect(WorkspaceApp.filter(apps, query: "zzz", source: nil).isEmpty)
    }

    #if canImport(WebKit)
    /// WebKit's Swift async witness for media capture permissions is
    /// `decideMediaCapturePermissionsFor:initiatedBy:type:`, not
    /// `requestMediaCapturePermissionFor:initiatedByFrame:type:`. Because
    /// `WKUIDelegate` is an optional `@objc` protocol, the wrong name compiles
    /// silently without exporting the Objective-C selector WebKit calls.
    @MainActor
    @Test func mediaCaptureDelegateUsesAsyncWitnessSelector() {
        let selector = Selector(("webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:"))
        #expect(MediaPermissionWitness().responds(to: selector))
        #expect(!MisnamedMediaPermissionDelegate().responds(to: selector))
    }
    #endif

    /// Every `WKUIDelegate` in `Apps/` that handles media capture permissions
    /// uses the async witness (`decideMediaCapturePermissionsFor` / `initiatedBy`)
    /// rather than the silently non-conforming `requestMediaCapturePermissionFor`.
    @Test func appWebDelegatesUseMediaCaptureAsyncWitness() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let apps = root.appendingPathComponent("Apps")
        let files = FileManager.default.enumerator(at: apps, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        var checked: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            guard text.contains("WKUIDelegate"), text.contains("WKMediaCaptureType") else { continue }
            #expect(text.contains("decideMediaCapturePermissionsFor"), "\(file.lastPathComponent) must use decideMediaCapturePermissionsFor")
            #expect(!text.contains("requestMediaCapturePermissionFor"), "\(file.lastPathComponent) must not use misnamed requestMediaCapturePermissionFor")
            if let start = text.range(of: "decideMediaCapturePermissionsFor "),
               let end = text.range(of: "WKMediaCaptureType", range: start.upperBound..<text.endIndex) {
                let signature = text[start.lowerBound..<end.upperBound]
                #expect(signature.contains("initiatedBy "), "\(file.lastPathComponent) must use `initiatedBy` label (not `initiatedByFrame`)")
                #expect(!signature.contains("initiatedByFrame"), "\(file.lastPathComponent) must not use `initiatedByFrame` in media capture delegate")
            } else {
                Issue.record("\(file.lastPathComponent) is missing a decideMediaCapturePermissionsFor(_:origin:initiatedBy:type:) signature")
            }
            checked.append(file.lastPathComponent)
        }
        #expect(checked.contains("OrgPageSheet.swift"))
        #expect(checked.count >= 4)
    }
}

#if canImport(WebKit)
@MainActor
private final class MediaPermissionWitness: NSObject, WKUIDelegate {
    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .grant
    }
}

@MainActor
private final class MisnamedMediaPermissionDelegate: NSObject, WKUIDelegate {
    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .grant
    }
}
#endif
