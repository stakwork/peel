import Foundation
import Testing
@testable import PeelCore

/// A worker's invite as a link (docs/phases/13-worker-invite-iphone.md):
/// `peel://join?…` as strut's join page opens Peel, the clipboard's whole
/// `sphinx.chat://?action=i&…` link or strut's join link, each taken as its
/// `peel://join?…` link, and the `a=` that names the app to open. The cases
/// are Android's `InviteLinkTest`.
struct InviteLinkTests {
    let link = "peel://join?action=i&d=abc"
    let sphinxLink = "sphinx.chat://?action=i&d=abc"
    /// A worker's Tasks address, percent-encoded as it rides in `a=`.
    let worker = "https%3A%2F%2Facme.example.com%2Fpublic%2F%3Fapp%3Dworker"
    let tasks = "https%3A%2F%2Fs.example%2F%3Fapp%3Dstrut%252Fworker%26solo%3D1%26public%3D1%26input%3Dinvite%253Dstrut-invite.eyJ9.sig%2526type%253Dbook-scan-page"
    let tasksURL = "https://s.example/?app=strut%2Fworker&solo=1&public=1&input=invite%3Dstrut-invite.eyJ9.sig%26type%3Dbook-scan-page"

    func peel(_ text: String) throws -> String? { InviteLink.fromPeelLink(try #require(URL(string: text))) }

    // MARK: peel:// links made and read

    @Test func anInviteLinkOfEitherFormIsSharedAsAPeelLink() throws {
        #expect(InviteLink.peelLink(from: sphinxLink) == link)
        #expect(InviteLink.peelLink(from: "sphinx.chat://?action=i&d=abc&a=x%2Fy") == "peel://join?action=i&d=abc&a=x%2Fy")
        // A peel://join link, as the core makes it since v0.8.46, is shared as made.
        #expect(InviteLink.peelLink(from: link) == link)
        #expect(InviteLink.peelLink(from: "PEEL://JOIN?action=i&d=abc") == link)
        // What is made reads back as itself.
        #expect(try peel(#require(InviteLink.peelLink(from: sphinxLink))) == link)
    }

    @Test(arguments: [
        "", "hello", "sphinx.chat://?action=i", "sphinx.chat://?action=i&d=", "sphinx.chat://?action=i&action=i&d=abc",
        "sphinx.chat://?action=i&d=abc#x", "sphinx.chat://?action=tribeV2&d=abc", "peel://join?action=i",
        "peel://join?action=i&d=abc#x", "peel://join?d=abc",
    ])
    func onlyAnInviteIsMadeIntoAPeelLink(_ text: String) {
        #expect(InviteLink.peelLink(from: text) == nil)
    }

    @Test func aPeelLinkOnTheClipboardIsTakenAsItIs() {
        #expect(InviteLink.fromClipboard("peel://join?action=i&d=abc") == link)
        #expect(InviteLink.fromClipboard("  PEEL://join?action=i&d=abc\n") == link)
        #expect(InviteLink.fromClipboard("peel://join?action=i&action=i&d=abc") == nil)
        #expect(InviteLink.fromClipboard("peel://join/x?action=i&d=abc") == nil)
        #expect(InviteLink.fromClipboard("peel://join?action=i&d=abc#x") == nil)
        #expect(InviteLink.fromClipboard("peel://u@join?action=i&d=abc") == nil)
        #expect(InviteLink.fromClipboard("peel://join?action=i") == nil)
    }

    // MARK: peel://join

    @Test func aPeelJoinLinkIsKeptWithItsQuery() throws {
        #expect(try peel("peel://join?action=i&d=abc&c=BBBB&a=\(worker)") == "peel://join?action=i&d=abc&c=BBBB&a=\(worker)")
        #expect(try peel("PEEL://JOIN?action=i&d=abc") == link)
        #expect(try peel("peel://join/?action=i&d=abc") == link)
        // The a= rides through whole, so the app is read from the link.
        let kept = try #require(try peel("peel://join?action=i&d=abc&a=\(tasks)"))
        #expect(InviteLink.appOf(kept)?.url.absoluteString == tasksURL)
    }

    /// Whatever form came, the invite field and the core get the peel://join link.
    @Test func everyFormIsNormalizedToThePeelLink() {
        #expect(InviteLink.normalized(sphinxLink) == link)
        #expect(InviteLink.normalized("  \(link)\n") == link)
        #expect(InviteLink.normalized("https://s.example/public/join#action=i&d=abc") == link)
        #expect(InviteLink.normalized("SPHINX.CHAT://?action=i&d=abc") == link)
        // Not an invite: trimmed, for the caller to refuse.
        #expect(InviteLink.normalized(" hello ") == "hello")
        #expect(InviteLink.normalized("d=abc") == "d=abc")
    }

    /// Any page can open a `peel:` link, so only a well-formed invite does.
    @Test(arguments: [
        "peel://join", "peel://join?", "peel://join?action=i", "peel://join?action=i&d=", "peel://join?d=abc",
        "peel://join?action=i&action=i&d=abc", "peel://join?action=tribeV2&d=abc",
        "peel://join/x?action=i&d=abc", "peel://join?action=i&d=abc#x", "peel://u@join?action=i&d=abc",
        "peel://open?action=i&d=abc", "peel://home-setup?action=i&d=abc", "https://join?action=i&d=abc",
        "sphinx.chat://?action=i&d=abc",
    ])
    func whatIsNoJoinLink(text: String) throws {
        #expect(try peel(text) == nil)
    }

    // MARK: The clipboard

    @Test func anInviteLinkOnTheClipboardIsTakenWholeWithItsApp() {
        let app = "https%3A%2F%2Fs.example%2F%3Fapp%3Dstrut%252Fworker%26solo%3D1%26public%3D1"
        let copied = "sphinx.chat://?action=i&d=abc&c=BBBB&a=\(app)"
        let asPeel = "peel://join?action=i&d=abc&c=BBBB&a=\(app)"
        #expect(InviteLink.fromClipboard(copied) == asPeel)
        #expect(InviteLink.fromClipboard("  \(copied)\n") == asPeel)
        #expect(InviteLink.appOf(InviteLink.fromClipboard(copied)!)?.url.absoluteString == "https://s.example/?app=strut%2Fworker&solo=1&public=1")
        #expect(InviteLink.fromClipboard("SPHINX.CHAT://?action=i&d=abc") == link)
    }

    @Test(arguments: [
        "", "   ", "hello", "d=abc", "action=i&d=abc",
        "sphinx.chat://?action=tribeV2&pubkey=x",
        "sphinx.chat://?action=i", "sphinx.chat://?action=i&d=", "sphinx.chat://?d=abc",
        "sphinx.chat://?action=i&action=i&d=abc",
        "sphinx.chat://?action=i&d=abc and more words", "peel://join?action=i&d=abc and more words",
    ])
    func nothingElseSomeoneCopiedIsTaken(text: String) {
        #expect(InviteLink.fromClipboard(text) == nil)
    }

    @Test func noTextAndTooMuchTextAreNotAnInvite() {
        #expect(InviteLink.fromClipboard(nil) == nil)
        #expect(InviteLink.fromClipboard("sphinx.chat://?action=i&d=" + String(repeating: "a", count: InviteLink.maxLength)) == nil)
    }

    /// The link a worker is sent is strut's join page, the invite after its `#`.
    @Test func strutsJoinLinkIsTakenAsTheLinkThePageOpensPeelWith() {
        let asTapped = "peel://join?action=i&d=abc&c=BBBB&a=\(tasks)"
        let join = "https://s.example/public/join#action=i&d=abc&c=BBBB&a=\(tasks)"
        #expect(InviteLink.fromClipboard(join) == asTapped)
        #expect(InviteLink.fromClipboard("\n\(join) ") == asTapped)
        // The page's own ?lang=, an upper-case scheme, and a sphinx.chat://? after the # (the page drops it too).
        #expect(InviteLink.fromClipboard("https://s.example/public/join?lang=es#action=i&d=abc&c=BBBB&a=\(tasks)") == asTapped)
        #expect(InviteLink.fromClipboard("HTTPS://s.example/public/join#action=i&d=abc&c=BBBB&a=\(tasks)") == asTapped)
        #expect(InviteLink.fromClipboard("https://s.example/public/join#sphinx.chat://?action=i&d=abc&c=BBBB&a=\(tasks)") == asTapped)
        #expect(InviteLink.appOf(InviteLink.fromClipboard(join)!)?.url.absoluteString == tasksURL)
    }

    @Test(arguments: [
        "http://s.example/public/join#action=i&d=abc",
        "https://s.example/public/joinx#action=i&d=abc",
        "https://s.example/join#action=i&d=abc",
        "https://s.example/public/join/#action=i&d=abc",
        "https://u:p@s.example/public/join#action=i&d=abc",
        "https://s.example/public/join",
        "https://s.example/public/join#",
        "https://s.example/public/join#action=tribeV2&pubkey=x",
        "https://s.example/public/join#action=i&d=",
        "https://s.example/public/join#action=i&d=abc and more",
        "peel://open?url=https%3A%2F%2Fs.example%2Fpublic%2Fjoin#action=i&d=abc",
    ])
    func whatIsNoJoinLinkOnTheClipboard(text: String) {
        #expect(InviteLink.fromClipboard(text) == nil)
    }

    // MARK: a=

    @Test func aWorkersLinkNamesTheAppToOpenByAPeelOpenLinksRules() throws {
        let app = try #require(InviteLink.appOf("sphinx.chat://?action=i&d=abc&c=def&a=\(worker)"))
        #expect(app.url.absoluteString == "https://acme.example.com/public/?app=worker")
        #expect(app.app == "worker")
        #expect(app.origin == "https://acme.example.com")
        #expect(app.seller.absoluteString == "https://acme.example.com")
        let same = try #require(URL(string: "https://acme.example.com/public/?app=worker"))
        #expect(app == PublicAppLink(same))
        // Anywhere in the link, and a plus stays a plus.
        let plus = InviteLink.appOf("sphinx.chat://?a=https%3A%2F%2Facme.example.com%2Fa+b&action=i&d=abc")
        #expect(plus?.url.absoluteString == "https://acme.example.com/a+b")
    }

    @Test(arguments: [
        "",                                                   // no a=
        "&a=",
        "&a=http%3A%2F%2Facme.example.com",                   // not https, off this machine
        "&a=javascript%3Aalert(1)",
        "&a=https%3A%2F%2Facme.example.com%2F%23x",           // a fragment
        "&a=https%3A%2F%2Fu%3Ap%40acme.example.com",          // credentials
        "&a=https%3A%2F%2Facme.example.com%2F%3Fapp%3Da%26app%3Db",
        "&a=https%3A%2F%2Facme.example.com%2",                // a broken escape
        "&aa=https%3A%2F%2Facme.example.com%2Fpublic%2F%3Fapp%3Dworker",
        "&app=https%3A%2F%2Facme.example.com%2Fpublic%2F%3Fapp%3Dworker",
    ])
    func noAppOrOneThatFailsTheRulesOpensNothing(tail: String) {
        #expect(InviteLink.appOf(link + tail) == nil)
    }

    @Test func twoAppsOpenNeither() {
        #expect(InviteLink.appOf("\(link)&a=\(worker)&a=\(worker)") == nil)
    }

    /// Wherever its sections start: the join link's `#`, the sphinx link's `?`, or none (a bare `d=…&a=…`).
    @Test func anInvitePastedOrScannedNamesItsAppWhereverItsSectionsStart() {
        let join = "https://s.example/public/join#action=i&d=abc&c=BBBB&a=\(tasks)"
        #expect(InviteLink.appOf(join)?.url.absoluteString == tasksURL)
        #expect(InviteLink.appOf("https://s.example/public/join?lang=es#action=i&d=abc&a=\(tasks)")?.url.absoluteString == tasksURL)
        #expect(InviteLink.appOf("sphinx.chat://?action=i&d=abc&a=\(tasks)")?.url.absoluteString == tasksURL)
        #expect(InviteLink.appOf("d=abc&c=BBBB&a=\(tasks)")?.url.absoluteString == tasksURL)
        // A join link with no a= opens nothing; the invite is read as before.
        #expect(InviteLink.appOf("https://s.example/public/join#action=i&d=abc") == nil)
    }

    // MARK: normalized

    @Test func everyFormNormalizesToTheSphinxLink() {
        #expect(InviteLink.normalized("peel://join?action=i&d=abc") == link)
        #expect(InviteLink.normalized("  https://s.example/public/join#action=i&d=abc\n") == link)
        #expect(InviteLink.normalized(" \(link) ") == link)
    }

    @Test func textThatIsNoInviteComesBackTrimmed() {
        #expect(InviteLink.normalized("  not an invite ") == "not an invite")
        #expect(InviteLink.normalized("peel://join?action=i") == "peel://join?action=i")
    }
}

/// A shared invite: its https join link and the message around it.
struct InviteShareMessageTests {
    let link = "peel://join?action=i&d=abc&c=BBBB"
    let sphinxLink = "sphinx.chat://?action=i&d=abc&c=BBBB"

    @Test func joinLinkReadsBackAsTheSameInvite() throws {
        let joined = try #require(InviteLink.joinLink(link))
        #expect(joined == "https://strut.stadeum.stakwork.ai/public/join#action=i&d=abc&c=BBBB")
        #expect(InviteLink.joinLink(sphinxLink) == joined)
        #expect(InviteLink.fromClipboard(joined) == link)
        #expect(InviteLink.joinLink("action=i&d=abc", host: "https://h.example/") == "https://h.example/public/join#action=i&d=abc")
    }

    @Test(arguments: ["", "hello", "sphinx.chat://?action=i", "sphinx.chat://?action=i&d=", "sphinx.chat://?action=i&d=a#b",
                      "sphinx.chat://?action=i&d=a b", "sphinx.chat://?action=x&d=abc", "peel://join?action=i", "peel://join?action=i&d=a#b"])
    func joinLinkRefusesWhatIsNotAnInvite(_ text: String) {
        #expect(InviteLink.joinLink(text) == nil)
    }

    @Test func findTakesTheFirstInviteInText() {
        let english = InviteShare.message(link: link, inviterAlias: "Ana", note: nil)
        #expect(InviteLink.find(in: english) == link)
        #expect(InviteLink.fromClipboard(english) == link)
        #expect(InviteLink.find(in: "Join me: \(link).") == link)
        #expect(InviteLink.find(in: "(\(link))") == link)
        #expect(InviteLink.find(in: "Join me: \(sphinxLink).") == link)
        #expect(InviteLink.find(in: "a sphinx.chat://?action=i&d=one b peel://join?action=i&d=two") == "peel://join?action=i&d=one")
        #expect(InviteLink.normalized(english) == link)
        #expect(InviteLink.find(in: "nothing to see https://example.com/x") == nil)
        #expect(InviteLink.fromClipboard("just words") == nil)
        #expect(InviteLink.fromClipboard(String(repeating: "word ", count: 5000) + link) == nil)
    }

    @Test func findReadsTheSpanishMessage() {
        let spanish = "Ana te invitó a Peel, una app privada de chat y billetera.\n\n1. Abre este enlace en tu teléfono:\n"
            + "https://strut.stadeum.stakwork.ai/public/join#action=i&d=abc&c=BBBB\n2. Abre Peel."
        #expect(InviteLink.find(in: spanish) == link)
    }

    @Test func theMessageCarriesTheJoinLinkAndWhoInvited() {
        let named = InviteShare.message(link: link, inviterAlias: " Ana ", note: "Come chat with me")
        #expect(named.hasPrefix("Come chat with me\n\n"))
        #expect(named.contains("https://strut.stadeum.stakwork.ai/public/join#action=i&d=abc&c=BBBB"))
        #expect(!named.contains("sphinx.chat://"))
        #expect(!named.contains("peel://"))
        #expect(named.contains("Ana invited you to Peel"))
        #expect(named.contains("\"Join with an invite\""))
        let anonymous = InviteShare.message(link: link, inviterAlias: nil, note: nil)
        #expect(anonymous.hasPrefix("You're invited to Peel, a private chat and wallet app."))
        #expect(InviteShare.message(link: "junk", inviterAlias: "", note: nil).contains("junk"))
    }
}
