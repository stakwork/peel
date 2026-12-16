import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// A strut's page as its member (`OrgPageRequest`): the page and its token, where the token may go, and what a link inside it opens.
@MainActor
struct OrgPageRequestTests {
    @Test(arguments: [
        ("https://acme.sphinx.chat/lab/?app=x&solo=1", "https://acme.sphinx.chat", "/lab/"),
        ("https://ACME.sphinx.chat:443/lab/?app=x&solo=1", "https://acme.sphinx.chat", "/lab/"),
        ("http://127.0.0.1:3417/?app=x&solo=1", "http://127.0.0.1:3417", "/"),
    ])
    func aPageKeepsToItsStrutsFolder(page: String, origin: String, folder: String) {
        let request = OrgPageRequest(url: URL(string: page)!, token: "t\"</script>", peer: "acme", workspace: "Acme")
        #expect(request.origin == origin && request.folder == folder)
        #expect(request.serves(URL(string: origin + folder + "jobs/j/files/a.md?t=1")!))
        #expect(!request.serves(URL(string: "https://evil.example" + folder)!))
        if folder != "/" { #expect(!request.serves(URL(string: origin + "/other/")!)) }
        #expect(request.request.value(forHTTPHeaderField: "Authorization") == "Bearer t\"</script>")
        #expect(request.request.url == request.url && !request.url.absoluteString.contains("script"))
        // The token rides as a JSON literal, checked against the origin and the folder before it is set.
        #expect(request.handOver.contains(#"["\#(origin)","\#(folder)","t\"</script>"]"#))
        #expect(request.handOver.contains("location.origin === origin && location.pathname.startsWith(folder)"))
    }

    /// On the iPhone a page's link to another app opens that app alone on
    /// the server's strut, at the view it names, with the token; a page loaded
    /// again goes where it moved to, with the token, while that is strut's UI.
    @Test func aLinkToAnotherAppOpensItAloneOnTheServersStrutWithTheToken() throws {
        let request = OrgPageRequest(url: URL(string: "https://acme.sphinx.chat/lab/?app=x&solo=1")!, token: "t", peer: "acme", workspace: "Acme")
        let board = URL(string: "https://acme.sphinx.chat/lab/?app=board&input=v%3D1")!
        let link = try #require(request.appLink(board, from: request.url))
        let there = try #require(request.request(for: link))
        #expect(there.url?.absoluteString == "https://acme.sphinx.chat/lab/?app=board&input=v%3D1&solo=1")
        #expect(there.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        // From a file (words a model wrote), none.
        #expect(request.appLink(board, from: URL(string: "https://acme.sphinx.chat/lab/?artifact=%2Fjobs%2Fj%2Ffiles%2Fr.md&solo=1")!) == nil)
        // Another service on the host, no app, or another peer's app: no link.
        #expect(request.appLink(URL(string: "https://acme.sphinx.chat/other/?app=board")!, from: request.url) == nil)
        #expect(request.appLink(URL(string: "https://acme.sphinx.chat/lab/?wf=clip&run=1")!, from: request.url) == nil)
        #expect(request.appLink(URL(string: "https://acme.sphinx.chat/lab/?app=%40globex%2Fx")!, from: request.url) == nil)
        let moved = URL(string: "https://acme.sphinx.chat/lab/?app=x&input=v%3D2&solo=1")!
        #expect(request.request(at: moved)?.url == moved)
        #expect(request.request(at: moved)?.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        // A file opened in place, or anywhere else: not this.
        #expect(request.request(at: URL(string: "https://acme.sphinx.chat/lab/jobs/j/files/a.pdf?t=1")!) == nil)
        #expect(request.request(at: URL(string: "https://evil.example/lab/?app=x")!) == nil)
    }

    /// A message URL matching a linked box's strut UI and carrying `?app=`
    /// (with optional `&version=` and `&input=`) resolves to a `StrutAppLink`
    /// and forwards its `input` into the authenticated `OrgPageRequest`.
    @Test func aLinkedBoxMatchesItsOwnAppURLsAndForwardsInput() throws {
        let now = Date()
        let rootBox = BoxLink(
            url: URL(string: "https://strut.peel.stadeum.ai")!, actor: "ada", name: "Ada",
            token: "tok-1", exp: now.addingTimeInterval(3600), linkedAt: now, renewedAt: now
        )
        let mountedBox = BoxLink(
            url: URL(string: "https://swarm.example.com/lab")!, actor: "ada", name: "Ada",
            token: "tok-2", exp: now.addingTimeInterval(3600), linkedAt: now, renewedAt: now
        )

        let devopsURL = URL(
            string: "https://strut.peel.stadeum.ai/?app=stadeum%2Fdevops%2Fapp&input=page%3Dinventory%26kind%3DDevOpsStorage%26open_id%3Dvol-0219a207e359c3d66%26jamie%3D1%26prompt%3DVolume%2Bpeel."
        )!
        let link = try #require(rootBox.appLink(from: devopsURL))
        #expect(link.app == .app("stadeum/devops/app"))
        #expect(link.input == "page=inventory&kind=DevOpsStorage&open_id=vol-0219a207e359c3d66&jamie=1&prompt=Volume+peel.")

        // Exact percent-encoded app= and unencoded app= URLs from tribe report both parse cleanly.
        let encodedDevopsURL = URL(
            string: "https://strut.peel.stadeum.ai/?app=stadeum%2Fdevops%2Fapp&input=page%3Dinventory%26kind%3DDevOpsStorage%26open_id%3Dvol-0219a207e359c3d66%26jamie%3D1"
        )!
        let unencodedDevopsURL = URL(
            string: "https://strut.peel.stadeum.ai/?app=stadeum/devops/app&input=page%3Dinventory%26kind%3DDevOpsStorage%26open_id%3Dvol-0219a207e359c3d66%26jamie%3D1"
        )!
        let expectedDevopsLink = StrutAppLink(
            app: .app("stadeum/devops/app"),
            input: "page=inventory&kind=DevOpsStorage&open_id=vol-0219a207e359c3d66&jamie=1"
        )
        #expect(rootBox.appLink(from: encodedDevopsURL) == expectedDevopsLink)
        let unencodedLink = try #require(rootBox.appLink(from: unencodedDevopsURL))
        #expect(unencodedLink == expectedDevopsLink)

        let page = try #require(rootBox.home.showing(link))
        #expect(page.request.value(forHTTPHeaderField: "Authorization") == "Bearer tok-1")
        let roundTripped = try #require(StrutAppLink(page.url, folder: "/", from: .org))
        #expect(roundTripped == link)

        // Box linked without `strut.` prefix (e.g. https://peel.stadeum.ai) matches https://strut.peel.stadeum.ai/?app=...
        // and vice versa; token is still sent only to the box's own URL.
        let bareHostBox = BoxLink(
            url: URL(string: "https://peel.stadeum.ai")!, actor: "ada", name: "Ada",
            token: "tok-3", exp: now.addingTimeInterval(3600), linkedAt: now, renewedAt: now
        )
        #expect(bareHostBox.appLink(from: unencodedDevopsURL) == unencodedLink)
        let bareHostPage = try #require(bareHostBox.home.showing(unencodedLink))
        #expect(bareHostPage.url.host() == "peel.stadeum.ai")
        #expect(rootBox.appLink(from: URL(string: "https://peel.stadeum.ai/?app=stadeum/devops/app&input=jamie%3D1")!)
            == StrutAppLink(app: .app("stadeum/devops/app"), input: "jamie=1"))

        // Mounted bare host (e.g. https://peel.stadeum.ai/strut) still matches https://strut.peel.stadeum.ai/?app=...
        let mountedBareBox = BoxLink(
            url: URL(string: "https://peel.stadeum.ai/strut")!, actor: "ada", name: "Ada",
            token: "tok-5", exp: now.addingTimeInterval(3600), linkedAt: now, renewedAt: now
        )
        #expect(mountedBareBox.appLink(from: unencodedDevopsURL) == unencodedLink)

        // Box stored with a trailing slash still normalizes its folder to "/".
        let trailingSlashBox = BoxLink(
            url: URL(string: "https://strut.peel.stadeum.ai/")!, actor: "ada", name: "Ada",
            token: "tok-4", exp: now.addingTimeInterval(3600), linkedAt: now, renewedAt: now
        )
        #expect(trailingSlashBox.appLink(from: unencodedDevopsURL) == unencodedLink)

        // Works without trailing slash and with &version=.
        let noSlash = URL(string: "https://strut.peel.stadeum.ai?app=stadeum/devops/app&version=v28&input=page%3Dalerts")!
        #expect(rootBox.appLink(from: noSlash) == StrutAppLink(app: .app("stadeum/devops/app@v28"), input: "page=alerts"))

        // Mounted box (/lab) matches with or without trailing slash, rejects sibling paths.
        let labWithSlash = URL(string: "https://swarm.example.com/lab/?app=board&input=v%3D1")!
        let labNoSlash = URL(string: "https://swarm.example.com/lab?app=board&input=v%3D1")!
        #expect(mountedBox.appLink(from: labWithSlash) == StrutAppLink(app: .app("board"), input: "v=1"))
        #expect(mountedBox.appLink(from: labNoSlash) == StrutAppLink(app: .app("board"), input: "v=1"))
        #expect(mountedBox.appLink(from: URL(string: "https://swarm.example.com/other/?app=board")!) == nil)

        // Non-matching host, unrelated subdomain, wrong scheme, non-app query, remote public app, or external URL: nil.
        #expect(rootBox.appLink(from: URL(string: "https://other.stadeum.ai/?app=stadeum/devops/app")!) == nil)
        #expect(rootBox.appLink(from: URL(string: "https://evil.strut.peel.stadeum.ai/?app=stadeum/devops/app")!) == nil)
        #expect(bareHostBox.appLink(from: URL(string: "http://strut.peel.stadeum.ai/?app=stadeum/devops/app")!) == nil)
        #expect(rootBox.appLink(from: URL(string: "https://strut.peel.stadeum.ai/?wf=infra-health-check&run=123")!) == nil)
        #expect(rootBox.appLink(from: URL(string: "https://strut.peel.stadeum.ai/?app=board&public=1&from=https%3A%2F%2Fa.co")!) == nil)
        #expect(rootBox.appLink(from: URL(string: "https://example.com/docs")!) == nil)
    }

    /// When `boxes.links` is empty, a `?app=<name>&input=...` URL targeting an
    /// app installed in `LocalApps` (on Peel's own strut) still matches and
    /// forwards `version` and `input`.
    @Test func localAppsMatchesInstalledAppURLsWhenNoBoxIsLinked() throws {
        let local = LocalApps()
        let devops = WorkspaceApp(peer: nil, name: "stadeum/devops/app", title: "DevOps", about: nil, version: "v28")
        local.apps = [devops]

        let encodedURL = URL(
            string: "https://strut.peel.stadeum.ai/?app=stadeum%2Fdevops%2Fapp&input=page%3Dinventory%26kind%3DDevOpsStorage%26open_id%3Dvol-0219a207e359c3d66%26jamie%3D1"
        )!
        let matched = try #require(local.appLink(for: encodedURL))
        #expect(matched.app == devops)
        #expect(matched.link == StrutAppLink(
            app: .app("stadeum/devops/app"),
            input: "page=inventory&kind=DevOpsStorage&open_id=vol-0219a207e359c3d66&jamie=1"
        ))

        let versionedURL = URL(
            string: "https://strut.peel.stadeum.ai/lab/?app=stadeum/devops/app&version=v28&input=jamie%3D1"
        )!
        let versioned = try #require(local.appLink(for: versionedURL))
        #expect(versioned.app == devops)
        #expect(versioned.link == StrutAppLink(app: .app("stadeum/devops/app@v28"), input: "jamie=1"))

        // Uninstalled app, deep non-mount path, remote public app, or non-app query: nil.
        #expect(local.appLink(for: URL(string: "https://strut.peel.stadeum.ai/?app=other/app")!) == nil)
        #expect(local.appLink(for: URL(string: "https://strut.peel.stadeum.ai/apps/stadeum/devops/app/v28/files/dist/index.html?app=stadeum/devops/app")!) == nil)
        #expect(local.appLink(for: URL(string: "https://strut.peel.stadeum.ai/?app=stadeum/devops/app&public=1&from=https%3A%2F%2Fa.co")!) == nil)
        #expect(local.appLink(for: URL(string: "https://strut.peel.stadeum.ai/?wf=infra-health-check&run=123")!) == nil)
    }
}
