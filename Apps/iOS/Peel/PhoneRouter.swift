import Observation
import PeelCore
import PeelUI
import SwiftUI
import UIKit

/// The phone's tabs (docs/design/iphone.md, decision 1): Chats, Payments,
/// Apps, You. Searching chats is a button in Chats' own bar (`ChatsTab`).
enum PhoneTab: Hashable {
    case chats, payments, apps, you
}

/// What Chats can push.
enum ChatsRoute: Hashable {
    case automations, threads, mentions
    /// A tribe or a direct message, by its chat id. The agent is a DM, so
    /// its chat is one of these too.
    case chat(String)
    /// A chat's details: a contact's, or a tribe's (`openDetails`).
    case details(String)
    /// A tribe's members, from its details.
    case members(String)

    /// The model's destination while this route is on top.
    var destination: AppModel.Destination {
        switch self {
        case .automations: .automations
        case .threads: .threads
        case .mentions: .mentions
        case .chat(let chat), .details(let chat), .members(let chat): .chat(chat)
        }
    }

    /// The route showing `destination`; nil for one Chats does not push.
    init?(_ destination: AppModel.Destination) {
        switch destination {
        case .automations: self = .automations
        case .threads: self = .threads
        case .mentions: self = .mentions
        case .chat(let chat): self = .chat(chat)
        case .payments, .authenticator, .apps, .account, .agent, .app, .boxApp, .segments: return nil
        }
    }

    /// A conversation or a screen of one (its details, its members): the
    /// tab bar hides while it is shown, and it goes when its chat does.
    var isConversation: Bool {
        switch self {
        case .chat, .details, .members: true
        case .automations, .threads, .mentions: false
        }
    }
}

/// What Payments can push.
enum PaymentsRoute: Hashable {
    /// One payment's detail, by `PaymentItem.id`.
    case payment(PaymentItem.ID)
    /// One calendar day's summarized 3-sat message fees, by `DailyMessageFees.id`.
    case messageFees(DailyMessageFees.ID)
}

/// Key for an app's kept web view inside Apps (`PhoneRouter.appPages`).
enum PhoneAppKey: Hashable {
    /// A linked Stadeum server's app, at the live version (`version == nil`) or a preview version.
    case box(box: URL, name: String, version: String?)
    /// A stranger's public app, by its normalized URL.
    case visit(url: URL)

    /// Same app across versions/reopens: opening a preview drops the live one (and vice versa).
    var owner: String {
        switch self {
        case .box(let box, let name, _): WorkspaceApp.id(box: box, name: name)
        case .visit(let url): "public:\(url.absoluteString)"
        }
    }
}

/// A kept app page in `PhoneRouter.appPages`.
@MainActor
enum KeptPhonePage {
    case org(OrgPageState<OrgPageRequest>)
    case visit(OrgPageState<PublicPage>)

    func tearDown() {
        switch self {
        case .org(let state): state.tearDown()
        case .visit(let state): state.tearDown()
        }
    }
}

/// What Apps can push: an app, opened inside the tab like any screen of
/// Peel's, with ‹ to leave it, rather than a sheet over everything. Apps is
/// every app's home, so whichever way one is opened (its row, a worker's
/// invite, a `peel://open` link) it is shown here.
enum AppsRoute: Hashable {
    /// A linked Stadeum server's app, with the person's token.
    case org(OrgPageRequest, keep: PhoneAppKey)
    /// A public app, with no credential (strut's R7).
    case visit(PublicPage, keep: PhoneAppKey)

    var keepKey: PhoneAppKey {
        switch self {
        case .org(_, let keep), .visit(_, let keep): keep
        }
    }

    /// One page is one route: the pages are compared by id.
    private var key: String {
        switch self {
        case .org(let page, _): "org:\(page.id)"
        case .visit(let page, _): "visit:\(page.id)"
        }
    }

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }
}

/// What You can push.
enum YouRoute: Hashable {
    case authenticator, agent, voice, alerts, words, changePIN, boostAmount, server, connectedApps, sitePermissions, diagnostics
}

/// An external web link shown inside Peel's in-app Safari sheet.
struct WebSheetTarget: Identifiable, Equatable {
    let url: URL
    var id: String { url.absoluteString }
}

/// Which tab is shown and each tab's stack: the one place the phone's
/// navigation lives, so a screen, a notification or a link can open any of
/// it (`openChat`, `open(_:)`, `openThread`, `openPayment`).
///
/// The model's `destination` is still what is open, as on the Mac: it is
/// what marks a chat read, pauses a thread while on another tab or closes
/// one that is not its chat's, and keeps money notifications away from
/// Payments. The router writes it from what is on screen (`shown`), and
/// follows it when the model moves it itself (`focus(on:)`, `openThread`,
/// `openFromNotification`, a chat removed), through `follow`.
@MainActor @Observable
final class PhoneRouter {
    var tab = PhoneTab.chats {
        didSet { if tab != oldValue { publish() } }
    }
    var chats: [ChatsRoute] = [] { didSet { publish() } }
    var payments: [PaymentsRoute] = []
    var apps: [AppsRoute] = []
    var you: [YouRoute] = []
    /// A linked server's page over everything (`OrgPageSheet`, full screen): a
    /// deliverable from the agent's DM, or a link tapped in a message. An
    /// app opened from Apps is pushed there instead (`openInApps`).
    var orgPage: OrgPageRequest?
    /// An external web link opened in Peel's in-app Safari sheet from a
    /// message link block's sidebar/in-app action.
    var webSheet: WebSheetTarget?
    /// Such a link that came while Peel was locked (or, for a new account,
    /// before it exists): opened once Peel is ready.
    var waitingLink: PublicAppLink?
    /// Whether `waitingLink` is the app a worker's invite named (`a=`): its
    /// page signs the account in with no question (`WalletHost.grantInvitePage`).
    /// Only that link: never carried to another one, and dropped with it.
    var waitingLinkInvited = false
    /// A `peel://tribe` link that came while Peel was locked: opened once Peel is ready (`openWaitingLink`).
    var waitingTribe: String?
    /// The invite a tapped `peel://join` link or the clipboard brought, as its
    /// `peel://join?…` link (`InviteLink`), for onboarding to fill in
    /// (`take(invite:)`). Held in memory only and never logged: an invite is a
    /// secret until it is used.
    var pendingInvite: String?
    /// Whether this process has looked on the clipboard for an invite
    /// (`takeClipboardInvite`): once, not again.
    @ObservationIgnored private var clipboardChecked = false
    /// The call screen is up over everything (`IOSCallScreen`); the call
    /// goes on, with its bar over the tabs, while it is down.
    var callShown = false
    /// The Talk screen is put away; the call goes on with `IOSOnTalkBar`.
    /// Reset when Talk starts or ends.
    var talkMinimized = false

    @ObservationIgnored private let model: AppModel
    /// Set while `follow` changes the tab and a stack together, so the
    /// model hears the outcome once rather than the tab with the old stack.
    @ObservationIgnored private var holding = false
    /// The thread whose sheet is going down (`thread`).
    private var closingThread: ThreadRef?
    /// Apps' web views kept across leaves (three at most, least recent torn
    /// down), so switching to Chats and returning to an app in Apps resumes
    /// right where the person left it without reloading.
    @ObservationIgnored let appPages = KeepAlive<PhoneAppKey, KeptPhonePage>(limit: 3) { $0.tearDown() }

    init(model: AppModel) {
        self.model = model
    }

    /// What the visible screen is, as the model names it.
    var shown: AppModel.Destination? {
        switch tab {
        case .chats: chats.last?.destination
        case .payments: .payments
        case .apps: .apps
        case .you: .account
        }
    }

    /// Back to a fresh Chats tab with nothing pushed: onboarding (an account
    /// forgotten from You, or a restore) must not reopen on the tab the last
    /// account was left on (Profile).
    ///
    /// `keepingInvite`: onboarding starting is the one reset that leaves an
    /// invite link's waiting app and its invite, which came before it (a cold
    /// launch by the link) and are what onboarding is for.
    func reset(keepingInvite: Bool = false) {
        holding = true
        tab = .chats
        chats = []
        payments = []
        apps = []
        you = []
        orgPage = nil
        evictAllPages()
        waitingTribe = nil
        if !keepingInvite {
            pendingInvite = nil
            waitingLink = nil
            waitingLinkInvited = false
        } else if !waitingLinkInvited {
            waitingLink = nil
        }
        holding = false
        publish()
    }

    /// A `peel://open?url=<address>` link (`PublicAppLink`): the app at that
    /// address over everything, loaded directly (strut's R7), once Peel is
    /// unlocked. A box's `peel://strut/link?…` (`BoxLinkOffer`): its
    /// question over You once Peel is unlocked (`MainTabs`), or why Peel
    /// won't sign it there. False for any other link.
    func open(peelLink url: URL) -> Bool {
        if let scheme = url.scheme?.lowercased(), scheme == "otpauth" || scheme == "otpauth-migration" {
            model.handleAuthenticatorURL(url)
            if model.phase == .ready, model.pendingAuthenticatorURI != nil {
                orgPage = nil
                tab = .you
                if you.last != .authenticator { you = [.authenticator] }
            }
            return true
        }
        if let offer = BoxLinkOffer(peelLink: url) {
            model.boxes.take(offer)
            // You's own page, where the boxes are listed.
            tab = .you
            you = []
            return true
        }
        if url.scheme?.lowercased() == "peel", url.host?.lowercased() == "stadeum" {
            if let offer = StadeumSignInOffer(peelLink: url) {
                model.stadeumSignIn.take(offer)
            } else {
                model.stadeumSignIn.takeInvalidLink()
            }
            return true
        }
        if let invite = InviteLink.fromPeelLink(url) {
            take(invite: invite)
            return true
        }
        // A tribe's `peel://tribe?pubkey=…&host=…`: its chat when this account is in it, else the Join sheet
        // filled in (`AppModel.openTribeLink`), once Peel is unlocked.
        if url.scheme?.lowercased() == "peel", url.host?.lowercased() == "tribe" {
            if TribeLink(peelLink: url) == nil {
                model.notice = String(localized: "That tribe link doesn't work: it needs the tribe's key and its tribes server.")
            } else if model.phase == .ready {
                model.openTribeLink(url.absoluteString)
            } else {
                waitingTribe = url.absoluteString
            }
            return true
        }
        guard let link = PublicAppLink(peelLink: url) else { return false }
        if model.phase == .ready {
            show(link, invited: false)
        } else {
            waitingLink = link
            waitingLinkInvited = false
        }
        return true
    }

    /// Peel ready: the link that waited for it opens.
    func openWaitingLink() {
        if model.phase == .ready, model.pendingAuthenticatorURI != nil {
            orgPage = nil
            tab = .you
            if you.last != .authenticator { you = [.authenticator] }
        }
        if model.phase == .ready, let tribe = waitingTribe {
            waitingTribe = nil
            model.openTribeLink(tribe)
        }
        guard model.phase == .ready, let link = waitingLink else { return }
        let invited = waitingLinkInvited
        waitingLink = nil
        waitingLinkInvited = false
        show(link, invited: invited)
    }

    /// A public app over everything, from a link or Apps' list. Kept for Apps
    /// first and, when a worker's invite named it, granted its sign-in, both
    /// before the page loads (`AppModel.openingPublicApp`).
    func open(_ link: PublicAppLink, invited: Bool = false) {
        show(link, invited: invited)
    }

    /// Shown inside Apps (`AppsRoute.visit`), its store listed for Forget
    /// (`PhoneWeb.remember`), and its web view kept across leaves (`appPages`).
    private func show(_ link: PublicAppLink, invited: Bool) {
        model.openingPublicApp(link, invited: invited)
        let key = PhoneAppKey.visit(url: link.url)
        let page: PublicPage
        if !invited, case .visit(let existing)? = appPages.existing(for: key), !existing.hasProblem {
            _ = appPages.value(for: key, owner: key.owner) { .visit(existing) }
            page = existing.page
        } else {
            if appPages.contains(key) { appPages.evict(where: { $0 == key }) }
            let fresh = PublicPage(link)
            _ = appPages.value(for: key, owner: key.owner) { .visit(OrgPageState(page: fresh)) }
            page = fresh
        }
        PhoneWeb.remember(page, in: model.profile)
        orgPage = nil
        tab = .apps
        apps = [.visit(page, keep: key)]
    }

    /// The kept box-app page for `key` when it is still healthy; evicts and
    /// returns nil if it failed to load so reopening fetches fresh.
    func keptOrgPage(for key: PhoneAppKey) -> OrgPageRequest? {
        guard case .org(let state)? = appPages.existing(for: key) else { return nil }
        if state.hasProblem {
            appPages.evict(where: { $0 == key })
            return nil
        }
        return state.page
    }

    func existingOrgState(for key: PhoneAppKey) -> OrgPageState<OrgPageRequest>? {
        if case .org(let state)? = appPages.existing(for: key) { state } else { nil }
    }

    func existingPublicState(for key: PhoneAppKey) -> OrgPageState<PublicPage>? {
        if case .visit(let state)? = appPages.existing(for: key) { state } else { nil }
    }

    /// A linked server's app from its row in Apps, pushed there and kept alive.
    func openInApps(_ page: OrgPageRequest, key: PhoneAppKey) {
        if case .org(let existing)? = appPages.existing(for: key), existing.page != page || existing.hasProblem {
            appPages.evict(where: { $0 == key })
        }
        _ = appPages.value(for: key, owner: key.owner) { .org(OrgPageState(page: page)) }
        orgPage = nil
        tab = .apps
        apps = [.org(page, keep: key)]
    }

    /// Tears down every kept app web view (lock, sign-out or reset).
    func evictAllPages() {
        appPages.evictAll()
    }

    /// Tears down kept app web views that are not currently pushed in Apps (memory warning).
    func evictBackgroundPages() {
        let onStack = Set(apps.map(\.keepKey))
        appPages.evict(where: { !onStack.contains($0) })
    }

    /// Tears down kept pages of boxes no longer linked.
    func evictUnlinkedBoxes(linked: Set<URL>) {
        appPages.evict(where: {
            if case .box(let box, _, _) = $0 { !linked.contains(box) } else { false }
        })
    }

    /// Pops and tears down kept box apps that are no longer listed.
    func evictUnlistedBoxApps(listed: Set<String>) {
        apps.removeAll {
            if case .org(_, let keep) = $0 { !listed.contains(keep.owner) } else { false }
        }
        appPages.evict(where: {
            if case .box = $0 { !listed.contains($0.owner) } else { false }
        })
    }

    /// Pops and tears down a public app removed from Apps.
    func evictPublicApp(_ link: PublicAppLink) {
        let key = PhoneAppKey.visit(url: link.url)
        apps.removeAll { $0.keepKey == key }
        appPages.evict(where: { $0 == key })
    }

    /// Pops and tears down kept public apps on an origin whose connection was disconnected.
    func evictPublicOrigin(_ origin: String) {
        let matches: (PhoneAppKey) -> Bool = { key in
            if case .visit(let url) = key { OrgPageRequest.origin(of: url) == origin } else { false }
        }
        apps.removeAll { matches($0.keepKey) }
        appPages.evict(where: matches)
    }

    // MARK: Worker invites

    /// A worker's invite (`InviteLink`), tapped as `peel://join?…` or taken
    /// off the clipboard: for a new account it is held for onboarding, which
    /// fills in its invite step, and the app it names (`a=`) waits to open
    /// once the account is ready with sign-in pre-granted; an account already
    /// here ignores the invite (saying so in a notice) and opens the app as an
    /// ordinary public app (consent sheet required, now if unlocked, else
    /// after the PIN), matching the Mac. A tapped link wins over the
    /// clipboard, which is then not read.
    func take(invite link: String) {
        clipboardChecked = true
        let hasAccount = model.profile?.hasAccount == true
        let invited = !hasAccount
        pendingInvite = hasAccount ? nil : link
        if hasAccount {
            // Said, not dropped silently: the invite only sets up a new account, and the app it names still opens below
            // as an ordinary public app (consent sheet required).
            model.notice = String(localized: "This invite is for setting up a new account. Peel already has an account on this iPhone. To use the invite, go to You → Forget this account first.")
        }
        guard let app = InviteLink.appOf(link) else { return }
        if model.phase == .ready {
            show(app, invited: invited)
        } else {
            waitingLink = app
            waitingLinkInvited = invited
        }
    }

    /// The invite step's Continue: the app its text names (`a=`) waits to open
    /// once the account is ready, whatever brought the invite (pasted, scanned,
    /// tapped or off the clipboard; for a tapped link, the same one again).
    func takeInviteApp(from text: String) {
        guard let app = InviteLink.appOf(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        waitingLink = app
        waitingLinkInvited = true
    }

    /// The invite waiting for onboarding, once: taken as it fills the invite
    /// step, so Back to the welcome screen and in again starts empty.
    func takePendingInvite() -> String? {
        defer { pendingInvite = nil }
        return pendingInvite
    }

    /// The invite strut's join page copied as it sent the worker to install
    /// Peel: nothing carries a tapped link across an install, so a Peel with
    /// no account and no invite in hand looks on the clipboard, once a
    /// process, as it first comes to the front. Nothing is read from an empty
    /// clipboard (`hasStrings`, which iOS does not ask about), and only a whole
    /// invite link is taken (`InviteLink.fromClipboard`), as a tapped one is,
    /// then cleared from the clipboard if it still holds it. Never logged or stored.
    /// Waits while Peel is still opening, and ends with an account found.
    func takeClipboardInvite() {
        guard !clipboardChecked, pendingInvite == nil else { return }
        switch model.phase {
        case .loading: return
        case .onboarding where model.profile?.hasAccount != true: break
        default:
            clipboardChecked = true
            return
        }
        guard UIApplication.shared.applicationState == .active else { return }
        clipboardChecked = true
        let pasteboard = UIPasteboard.general
        guard pasteboard.hasStrings else { return }
        let count = pasteboard.changeCount
        guard let text = pasteboard.string, let link = InviteLink.fromClipboard(text) else { return }
        take(invite: link)
        if pasteboard.changeCount == count { pasteboard.items = [] }
    }

    // MARK: Opening things

    /// A chat, pushed over the Chats list (or the list it was opened from,
    /// if Threads or Mentions is open), in the Chats tab.
    func openChat(_ chat: String) {
        model.destination = .chat(chat)
    }

    /// A message: its chat at the message, lit for a moment; with
    /// `inThread`, the thread sheet over it (`AppModel.focus(on:)`).
    func open(_ message: Message, inThread: Bool = false) {
        model.focus(on: message, inThread: inThread)
    }

    /// A chat's details (a contact's or a tribe's), pushed over its
    /// conversation: on top of it when it is the one shown, else with it
    /// under, in the tab showing chats.
    func openDetails(_ chat: String) {
        changeChatStack { stack in
            if stack.last != ChatsRoute.chat(chat) {
                stack = stack.filter { !$0.isConversation } + [.chat(chat)]
            }
            stack.append(.details(chat))
        }
    }

    /// A tribe's members, over its details.
    func openMembers(_ chat: String) {
        changeChatStack { $0.append(.members(chat)) }
    }

    /// Changes Chats' stack, and brings Chats to the front.
    private func changeChatStack(_ change: (inout [ChatsRoute]) -> Void) {
        var stack = chats
        change(&stack)
        tab = .chats
        chats = stack
    }

    /// A thread: its chat with the thread sheet over it.
    func openThread(_ thread: ThreadRef) {
        model.openThread(thread)
    }

    /// One payment's detail in Payments.
    func openPayment(_ id: PaymentItem.ID) {
        tab = .payments
        payments = [.payment(id)]
    }

    /// The thread sheet's binding: the model's open thread. Dismissed, it
    /// stays open in the model, rows and all, until the sheet has gone
    /// (`threadDismissed`), so it never slides down blank.
    var thread: Binding<ThreadRef?> {
        Binding { [self] in
            model.openThread == closingThread ? nil : model.openThread
        } set: { [self] thread in
            if let thread {
                closingThread = nil
                model.openThread(thread)
            } else {
                closingThread = model.openThread
            }
        }
    }

    /// The thread sheet has gone: its thread closes (its draft kept, as the
    /// model keeps drafts), unless it was opened again meanwhile.
    func threadDismissed() {
        if let closingThread, model.openThread == closingThread { model.closeThread() }
        closingThread = nil
    }

    // MARK: Keeping the model and the stacks together

    /// Tells the model what is now on screen.
    private func publish() {
        guard !holding else { return }
        let shown = shown
        if model.destination != shown {
            var quietly = Transaction()
            quietly.disablesAnimations = true
            withTransaction(quietly) { model.destination = shown }
        }
    }

    /// The model moved its destination itself (`focus(on:)`, `openThread`,
    /// a notification, a chat removed): show it. A chat goes on top of the
    /// list it was opened from (Threads, Mentions), replacing a chat
    /// already open; any other destination is its tab or its list. Called
    /// on every change, locked or not (`RootView`).
    func follow(_ destination: AppModel.Destination?) {
        guard destination != shown else { return }
        holding = true
        switch destination {
        case .chat(let chat):
            changeChatStack { $0 = $0.filter { !$0.isConversation } + [.chat(chat)] }
        case .threads, .mentions, .automations:
            tab = .chats
            chats = destination.flatMap(ChatsRoute.init).map { [$0] } ?? []
        case .payments:
            tab = .payments
        case .apps:
            tab = .apps
        case .account:
            tab = .you
        case .authenticator:
            tab = .you
            if you.last != .authenticator { you = [.authenticator] }
        case .agent, .app, .boxApp, .segments:
            // The Mac's own agent chat and an app in its detail column; on the
            // phone the agent is a DM and an app opens over everything
            // (`orgPage`), so the model is put back on what Chats shows.
            tab = .chats
        case nil:
            // What was open is gone (a chat removed): back to its list.
            chats.removeAll { $0.isConversation }
        }
        holding = false
        publish()
    }
}
