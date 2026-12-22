import Foundation
import Observation
import AgentKit
import PeelCore
import PeelDiagnostics

/// Everything the windows show, kept current from the engine and storage.
@MainActor @Observable
public final class AppModel {
    public enum Phase: Sendable { case loading, locked, onboarding, ready }

    /// How far a restore from twelve words has got, and why history (a
    /// restore's or a catch-up's) stopped, until it resumes.
    public struct RestoreProgress: Sendable {
        public struct Count: Sendable {
            public var reached: UInt64
            public var end: UInt64?

            public var fraction: Double? {
                guard let end, end > 0 else { return nil }
                return min(1, Double(reached) / Double(end))
            }
        }

        public enum Outcome: Sendable { case finished, failed(String) }

        /// A restore from the words has not finished, this launch or an earlier one.
        public var restoring = false
        public var contacts: Count?
        public var messages: Count?
        public var outcome: Outcome?

        public var finished: Bool {
            if case .finished = outcome { true } else { false }
        }

        public var paused: String? {
            if case .failed(let reason) = outcome { reason } else { nil }
        }

        /// A count's line on the restore screen: "120 of 300", "35 checked",
        /// or before any, "Waiting" ("None" once finished).
        public func label(_ count: Count?, noun: String) -> String {
            guard let count else { return finished ? String(localized: "None", table: "Shared") : String(localized: "Waiting", table: "Shared") }
            if let end = count.end { return String(localized: "\(count.reached.formatted()) of \(end.formatted())", table: "Shared") }
            return "\(count.reached.formatted()) \(noun)"
        }

        /// One line of the restore screen: what it is, its count or the
        /// connection, and how far along it is.
        public struct Line: Sendable {
            public enum State: Sendable { case waiting, active, done }

            public let title: String
            public let detail: String
            public let state: State
            public var fraction: Double?
        }

        /// The restore screen's lines: the account (its connection), then
        /// contacts, then messages, as the server sends them back.
        public func lines(connection: Engine.ConnectionState) -> [Line] {
            func state(started: Bool, done: Bool) -> Line.State {
                done ? .done : started ? .active : .waiting
            }
            return [
                Line(title: String(localized: "Account", table: "Shared"), detail: connection.label, state: connection == .connected ? .done : .active),
                Line(title: String(localized: "Contacts & Tribes", table: "Shared"), detail: label(contacts, noun: String(localized: "checked", table: "Shared")),
                     state: state(started: contacts != nil, done: messages != nil || finished)),
                Line(title: String(localized: "Messages", table: "Shared"), detail: label(messages, noun: String(localized: "received", table: "Shared")),
                     state: state(started: messages != nil, done: finished), fraction: messages?.fraction),
            ]
        }
    }

    /// What the sidebar has selected.
    public enum Destination: Hashable, Sendable {
        case threads, segments, mentions, automations, payments, authenticator, account
        /// The agent chat, Peel's own row in Direct messages.
        case agent
        case chat(String)
        /// Every app listed: on the Mac the person's own and the linked
        /// Stadeum servers' (`AppsView`), on the iPhone the servers'.
        case apps
        /// One of the person's own apps (no peer), or one on a peer of
        /// Peel's strut, by the peer's id and the app's name there; the
        /// Mac's alone, shown by its own strut.
        case app(peer: String?, name: String)
        /// An app a linked Stadeum server lists, by the server's address and
        /// the app's name there; the Mac's alone, shown by that server as its
        /// member (docs/box-apps.md). Never `app`, which Peel's own strut shows.
        case boxApp(box: URL, name: String)

        /// Where `app` opens: a server's as `boxApp`, any other as `app`.
        public static func showing(_ app: WorkspaceApp) -> Destination {
            app.box.map { .boxApp(box: $0, name: app.name) } ?? .app(peer: app.peer, name: app.name)
        }

        /// Whether this destination belongs to Chats: a chat, the agent, Mentions, or Threads.
        public var isChats: Bool {
            switch self {
            case .chat, .agent, .mentions, .threads: true
            case .apps, .app, .boxApp, .payments, .automations, .segments, .authenticator, .account: false
            }
        }
    }

    /// Account's categories, listed where the sidebar was while it is open.
    public enum AccountPage: Hashable, Sendable, CaseIterable {
        case profile, payments, assistant, brain, connections, dictation, notifications, security
    }

    public var phase: Phase = .loading {
        // Locked, no call is watched, and Authenticator re-locks immediately.
        didSet {
            if phase != oldValue {
                TimelineLog.log("app phase \(oldValue) -> \(phase)")
                calls.watchesRecent = phase == .ready
                if phase != .ready { lockAuthenticator() }
                phaseChanged(phase)
                updateActiveLease()
            }
        }
    }
    /// The Mac's dictation drops what it holds of the account when it locks or closes.
    @ObservationIgnored public var phaseChanged: @MainActor (Phase) -> Void = { _ in }
    public var connection: Engine.ConnectionState = .offline(retryIn: nil) {
        didSet {
            guard connection != oldValue else { return }
            // Caught up is of one connection: the next starts over.
            if connection != .connected { caughtUpHere = false }
            updateActiveLease()
        }
    }
    /// History was fetched to the end on this connection (`.caughtUp`); false
    /// from a new run (`.historyResumed`), a failure and any disconnect.
    public private(set) var caughtUpHere = false
    /// What the bolt shows: green only once synced, not merely connected.
    public var connectionHealth: ConnectionHealth {
        ConnectionHealth(connection: connection, caughtUp: caughtUpHere, failing: syncFailing)
    }
    /// The engine's catch-up keeps failing and is being retried (`.syncFailing`); false once caught up.
    public private(set) var syncFailing = false
    /// How many times the engine reloaded its state after the core failed (`.coreRecovered`), this launch.
    public private(set) var coreRecoveries = 0
    /// The conversation notices that tell of a connection failing, to drop once stale.
    @ObservationIgnored var connectionNotices = ConnectionNotices()
    /// The Mac's "in use here" lease (`ActiveLease`); idle on the iPhone.
    @ObservationIgnored let activeLease = ActiveLease()
    /// When a `readAll` may next be sent (`ReadAllGate`).
    @ObservationIgnored var readAllGate = ReadAllGate(defaults: .standard)
    public var conversations: [Conversation] = []
    /// The open chat's main conversation: in a tribe with threads collapsed,
    /// plus the messages its replies quote.
    public var timeline = Timeline.empty
    /// The chat whose messages `timeline` and `chatRows` hold: nil from a
    /// reset until they have loaded, so the chat's list is made once, with
    /// them, rather than empty and then again.
    public private(set) var loadedChat: String?
    public var destination: Destination? {
        didSet {
            // The Mac rail's Chats goes back to what was last open in it: a chat, Mentions or Threads.
            switch destination {
            case let dest? where dest.isChats: chatsReturn = dest
            // The Mac rail's Apps goes back to what was open in it: the store or an app.
            case .apps?: appsReturn = destination
            case .app(let peer, let name)?:
                appsReturn = destination
                // The Mac's Apps lists the apps opened last as Recent.
                if destination != oldValue { noteOpenedApp(WorkspaceApp.id(peer: peer, name: name)) }
            case .boxApp(let box, let name)?:
                appsReturn = destination
                if destination != oldValue { noteOpenedApp(WorkspaceApp.id(box: box, name: name)) }
            default: break
            }
            // The agent chat is its DM while it has one (`agentChat`).
            followAgentChat()
            if selectedChat != oldValue?.chat {
                dropStaleConnectionNotice()
                calls.chatChanged(to: selectedChat)
                newMessages = nil
                keepsUnread = nil
                // A jump into this chat (`focus(on:)`) set both just before.
                if focus?.message.chat != selectedChat {
                    focus = nil
                    timelineWindow = nil
                }
                newestLimit = Storage.pageSize
                loadingOlder = false
                observeMessages()
                checkOwnMessageStatus()
                if reader?.chat != selectedChat { reader = nil }
                if search?.chat != selectedChat { search = nil }
            }
            let nextThread = Self.threadAfterMoving(
                from: oldValue, to: destination, open: openThread, paused: pausedThread
            )
            pausedThread = nextThread.paused
            if openThread != nextThread.open { openThread = nextThread.open }
            markSelectedChatRead()
        }
    }
    /// The search open in the chat, if any (`ChatSearch.swift`).
    public var search: ChatSearch?
    /// The thread open in the side panel, and what it holds.
    public var openThread: ThreadRef? {
        didSet {
            if openThread != oldValue {
                if openThread != nil { detailsChat = nil; reader = nil }
                observeThread()
            }
        }
    }
    /// The thread open beside a chat when leaving Chats for another section
    /// (Apps, Payments, Automations, Segments, Account), reopened on returning
    /// to that chat (`threadAfterMoving`).
    @ObservationIgnored var pausedThread: ThreadRef?
    /// The chat whose details (a contact's, a tribe's) are open in the side
    /// panel, in the thread's place: opening either closes the other.
    public var detailsChat: String?
    /// A long message open whole in the reader (`openReader`): the chat's side
    /// panel on the Mac, a sheet on the iPhone. Never in a list.
    public var reader: ReaderMessage?
    public private(set) var thread: ChatThread?
    /// Threads this account started or wrote in, for the Threads list.
    public private(set) var threads: [ThreadSummary] = []
    /// What each composer is replying to.
    public var replyTargets: [ComposerID: Message] = [:]
    /// Files waiting in each composer until it sends.
    public var pendingFiles: [ComposerID: [URL]] = [:]
    /// The video compressions running for files in a tray or being sent, by
    /// the file picked (`AppModel+VideoUpload`).
    var videoJobs: [URL: VideoJob] = [:]
    /// Compressed copies waiting in a tray (or being sent): the bar follows their upload.
    var compressedCopies: Set<URL> = []
    /// The progress bar's state: compressing, then uploading a video.
    public internal(set) var transfer: TransferState = .idle
    /// The row whose upload feeds `transfer`'s uploading phase.
    var trackedUpload: Int64?
    /// Takes `transfer` down a moment after it is done.
    @ObservationIgnored var transferDismissal: Task<Void, Never>?
    /// The composer files are being dragged towards, for its overlay.
    public var dropTarget: ComposerID?
    /// The price in sats, as typed, the files in a composer are sold for; empty for free.
    public var attachmentPrices: [ComposerID: String] = [:]
    /// The pictures in the agent chat's tray its model may look at (on until the person turns one off).
    var modelSight = ModelSight()
    /// The composer whose Send sats panel is open, from its bolt.
    public var sendingSats: ComposerID?
    /// Bumped to put the cursor in a composer.
    public var composerFocus: [ComposerID: Int] = [:]
    /// The sidebar has the keyboard (a row was clicked): a chat opened from
    /// it leaves the cursor out of its composer, so the arrows go on moving.
    public var sidebarHasKeys = false
    /// The image viewer, when open.
    public var viewer: ImageViewerState?
    /// What each composer holds unsent, kept while a thread covers its
    /// chat or another chat is open.
    public var drafts: [ComposerID: String] = [:]
    /// The agent's device requests whose cards wait on you, by the agent's
    /// chat, then request id: their lines draw the card (`ChatRow.approval`).
    public var waitingCards: [String: [String: ToolIntent]] = [:] {
        didSet { if waitingCards[selectedChat ?? ""] != oldValue[selectedChat ?? ""] { rebuildChatRows() } }
    }
    /// The open chat's rows and the open thread's, worked out once per
    /// change of what they show rather than on every redraw.
    public private(set) var chatRows: [ChatRow] = [] {
        didSet { calls.refreshRecent(from: chatRows) }
    }
    public private(set) var threadRows: [ChatRow] = []
    /// The engine's aliases each tribe echoed back on your messages
    /// (`Engine.echoedOwnAliases`), and from them and your name what a
    /// mention of you looks like in each tribe and elsewhere
    /// (`mentionAliases(in:)`), worked out when either changes.
    @ObservationIgnored private var echoedAliases: [String: Set<String>] = [:]
    private var tribeMentionAliases: [String: Set<String>] = [:]
    private var plainMentionAliases: Set<String> = []
    /// Downloads, uploads and local copies of attachments, by message id;
    /// each observed on its own so a progress tick redraws only its tile.
    @ObservationIgnored public var attachmentHandles: [Int64: AttachmentHandle] = [:]
    /// The main window's menus and panels (`peelMenuHost(main:)`).
    @ObservationIgnored public weak var mainPresenter: (any MenuHosting)?
    /// The sidebar's search, which filters its lists.
    public var searchQuery = ""
    /// The messages that match it, in every chat (`SidebarSearch`).
    public let sidebarSearch = SidebarSearch()
    /// Which sidebar sections are open and shown in full, kept with the
    /// account (`Engine.sidebarLayout`).
    public var sidebarLayout = ChatSections.Layout() {
        didSet {
            guard sidebarLayout != savedLayout, let engine else { return }
            savedLayout = sidebarLayout
            let layout = sidebarLayout
            let recent = layout.combinedView != oldValue.combinedView ? layout.combinedView : nil
            Task {
                try? await engine.setSidebarLayout(layout)
                // Separated / Recent follows the account (`peel.chats_recent_view`); "Show all" stays here.
                if let recent { try? await engine.setChatsRecentView(recent) }
            }
        }
    }
    /// The saved layout with Separated / Recent from the synced preference
    /// when there is one, else the local `combinedView`; `allRecent` and the
    /// rest stay local (`current` while running, else the saved ones).
    static func layout(_ settings: Engine.Settings, keeping current: ChatSections.Layout? = nil) -> ChatSections.Layout {
        var layout = current ?? settings.sidebarLayout ?? ChatSections.Layout()
        if let recent = settings.chatsRecentView { layout.combinedView = recent }
        return layout
    }
    /// The layout as the account has it, so loading it saves nothing.
    @ObservationIgnored private var savedLayout = ChatSections.Layout()
    /// Bumped to put the cursor in the sidebar's search (⌘F with no chat open).
    public var sidebarSearchFocus = 0
    /// The rail's Chats (⌘1) asks the chat list for the keyboard, so Down
    /// and Up move through the chats at once; the list takes it as it
    /// shows and clears this (Tom, 2026-11-26).
    public var chatListWantsKeys = false
    public var myAlias: String?
    /// The photo sent with this account's messages, https or nil.
    public var myPhotoURL: String?
    public var myContactInfo: String? {
        didSet { myHue = PersonHue(pubkey: myPubkey ?? "", alias: nil, inTribe: false) }
    }
    /// The server this account talks to, as `host:port`.
    public var myServer: String?
    public var balanceMsat: UInt64? {
        didSet { if let balanceMsat { money.balance(balanceMsat) } }
    }
    /// Sats promised to people still offline (`Storage.waitingMsat`): still
    /// in the balance, but not to be spent again.
    public var waitingMsat: UInt64 = 0
    /// Whether the account's twelve words were checked (`Engine.wordsConfirmed`);
    /// true until the account loads, so nothing asks before it is known.
    public var wordsConfirmed = true
    /// "4,000 waiting", shown beside the balance; nil when nothing waits.
    public var waitingText: String? { waitingMsat > 0 ? "\(Sats.number(msat: waitingMsat)) waiting" : nil }
    /// "4,996 sats · 4,000 waiting"; nil until the server reports a balance.
    public var balanceText: String? { balanceMsat.map { Sats.format(msat: $0) + (waitingText.map { " · \($0)" } ?? "") } }
    /// Payments and boosts over this ask for a second click (`Engine`'s threshold).
    public var paymentConfirmationMsat = Engine.defaultPaymentConfirmationMsat
    /// Payments and boosts on their way to the engine, so a double click
    /// never sends one twice.
    @ObservationIgnored public var moneyInFlight: Set<String> = []
    /// Whether images and videos download as they show (Profile › Auto
    /// download media); on until the account says otherwise.
    public var autoDownloadsMedia = true
    /// What the one-tap Boost tips (the engine's boost amount).
    public var boostAmountMsat = Engine.defaultBoostAmountMsat
    /// A one-tap boost amount from another device the last Boost asked to
    /// confirm (`quickBoost`), and the notice that asked: the next Boost of
    /// that message sends it while the notice is still shown.
    @ObservationIgnored public var boostToConfirm: (messageID: Int64, msat: UInt64, notice: String)?
    /// Run headers' looked-up sender zones (nil: none), by chat, then
    /// alias and moment; see `withSenderZones`.
    @ObservationIgnored public var senderZoneCache: [String: [String: TimeZone?]] = [:]
    /// The senders whose zones are being read, by chat.
    @ObservationIgnored public var senderZonesAsked: [String: Set<String>] = [:]
    /// The latest error that belongs to no conversation (the engine's own,
    /// a failed observation), shown across the main window until dismissed.
    public var notice: String?
    /// The invite a tapped `peel://join` link brought, as the `sphinx.chat://?…` link the core reads,
    /// for onboarding to fill in (`takePendingInvite`). In memory only and never logged: an invite is a
    /// secret until it is used.
    public private(set) var pendingInvite: String?
    /// The origin of the app named (`a=`) by the invite that just created this
    /// account during onboarding: consumed once by `openingPublicApp(_:invited:)`
    /// so `WalletHost.grantInvitePage` is only reachable from new-account onboarding.
    @ObservationIgnored var onboardingInviteOrigin: String?

    /// Holds `link` for onboarding, or says why not when this Peel already has an account.
    public func take(invite link: String) {
        if profile?.hasAccount == true {
            notice = String(localized: "This Peel already has an account, so the invite wasn't used.", table: "Shared")
        } else {
            pendingInvite = link
        }
    }

    /// The invite waiting for onboarding, once.
    public func takePendingInvite() -> String? {
        defer { pendingInvite = nil }
        return pendingInvite
    }
    /// A tribe link to join that is waiting for its form (`openTribeLink`): the Join form over the window
    /// (the Mac's popover, the iPhone's sheet) with it filled in, until it closes.
    public var joiningTribeLink: String?
    /// Peel recorded a problem from the last run (a crash, or ended while it
    /// was in front): the notice offers the record (`AppModel+Diagnostics`).
    public var diagnosticsNotice = Diagnostics.previousRun().isProblem
    /// The record's text while its sheet is open.
    public var diagnosticsRecord: DiagnosticRecord?
    /// The notice a failed background check or online sync with the server put up
    /// (`Engine.Event.serverCheckError`): dismissed by itself once connected or recovered.
    @ObservationIgnored private var serverCheckNotice: String?
    /// A global notice about a connection failing while sending
    /// (`Engine.connectionFailedNotice`): dismissed once history is caught up.
    @ObservationIgnored private var syncedNotice: String?
    /// The latest error that belongs to a conversation, shown inside it.
    public var conversationNotices: [String: String] = [:]
    /// Unread counts and mute levels by chat.
    public var readStates: [String: ChatReadState] = [:]
    /// The open chat's read marker as it was when it opened, before it was
    /// marked read: "New messages" goes above the first incoming message
    /// past it. `after` is nil when nothing was unread, and once you send.
    private var newMessages: (chat: String, after: Int64?)? {
        didSet { newMessagesReached = false }
    }
    /// The chat's list has stood at its newest since "New messages" was
    /// placed: it stays drawn for the visit, but a list made again opens
    /// where it was (`anchor(of:)`), not at it. Read only as a list is made.
    @ObservationIgnored private var newMessagesReached = false
    /// Where each list stood when last still, by its composer: the chat's
    /// and each thread's, kept while Peel runs. Not observed: a list reads
    /// it only when it is made.
    @ObservationIgnored private var listAnchors: [ComposerID: ListAnchor] = [:]
    /// The open chat, marked unread by hand: it is not marked read again
    /// until you leave it, scroll to its bottom or send in it.
    private var keepsUnread: String?
    /// A message to scroll to and light up once its list shows it (the
    /// chat's, or with `inThread` its thread panel's); see `focus(on:)`.
    public var focus: FocusTarget?
    /// For `focus` on a message older than the newest 200: the open chat's
    /// timeline is a window from just before it, not its newest messages,
    /// so each change re-reads that window rather than everything since.
    /// Reaching the window's bottom takes it further (`chatListAtBottom`).
    private var timelineWindow: (start: TimelineStart, limit: Int)?
    /// How many of the open chat's newest messages its timeline reads, when
    /// no jump's window is open: a page more each time the list asks for
    /// older ones (`loadOlder`), back to one page on opening a chat.
    private var newestLimit = Storage.pageSize
    /// Whether the open chat may have messages above its timeline: it reads
    /// its newest messages, and as many came as were asked for.
    public var mayHaveOlder: Bool {
        timelineWindow == nil && timeline.messages.count >= newestLimit
    }
    /// Whether the open chat shows a jump's window rather than its newest messages.
    public var showsWindow: Bool { timelineWindow != nil }
    /// An older page asked for (`loadOlder`) and not here yet.
    public private(set) var loadingOlder = false
    /// Whether the open chat's list ends at its newest message: false while
    /// a window short of it is open.
    public var timelineReachesNewest: Bool {
        guard let timelineWindow else { return true }
        return timeline.messages.count < timelineWindow.limit
    }
    /// Unread mentions, muted chats too, for the sidebar's Mentions row:
    /// they agree with the rows' gold counts (`sidebarCount`).
    public var unreadMentions: Int {
        readStates.values.reduce(0) { $0 + $1.mentions }
    }
    /// Unread messages by each chat's notification level; the Dock badge.
    public var unreadCount: Int {
        readStates.values.reduce(0) { $0 + $1.shownUnread }
    }
    /// Why the last attempt to connect failed; cleared once connected.
    public var connectionError: String?
    /// When the engine will next try to reconnect, for a live countdown.
    public var reconnectAt: Date?
    public private(set) var checkingConnection = false
    public var showingConnection = false
    public var restoreProgress = RestoreProgress()
    /// Local notifications and the Dock badge.
    public let notifier: Notifier
    /// Sats arriving: the header's count-up and pill, Payments' unseen count.
    public let money = MoneyArrivals()
    /// Calls: presence, the recent calls, and the call this device is on.
    public let calls: CallStore
    /// Talk to Jamie: the voice call with a linked box's agent (docs/talk.md).
    public let talk: TalkStore
    /// Apps on Peel's own local Mac strut.
    public let localApps = LocalApps()
    /// The strut boxes this account is linked to (`Boxes`).
    public let boxes = Boxes()
    /// Background `GET /rooms` + `GET /inbox/changes` listener for linked Stadeum servers.
    @ObservationIgnored public private(set) var serverInbox: ServerInboxWatcher?
    /// Graph-backed `ServerEventStore` targeting the user's personal Strut
    /// (`BundledStrut` on Mac; Peel Home on iOS when linked). When `nil`,
    /// `ServerInboxWatcher` falls back to reading live from linked Stadeum
    /// servers' graph-native `GET /inbox` in memory (`d1 = a`).
    @ObservationIgnored public var serverEventStore: (any ServerEventStore)? {
        didSet {
            let store = serverEventStore
            guard let inbox = serverInbox else { return }
            Task {
                await inbox.setStore(store)
                if store != nil {
                    _ = await inbox.evaluatePendingEvents()
                    _ = await inbox.archiveSilentEvents()
                }
            }
        }
    }
    /// `Personal` -> `Server Alerts` Concept store (set on Mac when `BundledStrut` runs).
    @ObservationIgnored public var serverAlertRuleStore: (any ServerAlertRuleStore)? {
        didSet {
            let ruleStore = serverAlertRuleStore
            guard let inbox = serverInbox else { return }
            Task { await inbox.setRuleStore(ruleStore) }
        }
    }
    /// Local alert evaluator wired into `ServerInboxWatcher` (defaults to offline deterministic
    /// rules; upgraded to Concept + LLM evaluation on Mac when `BundledStrut` runs).
    @ObservationIgnored public var serverAlertEvaluator: (any ServerAlertEvaluator)? = LocalServerAlertEvaluator() {
        didSet {
            let evaluator = serverAlertEvaluator
            guard let inbox = serverInbox else { return }
            Task {
                await inbox.setEvaluator(evaluator)
                if evaluator != nil {
                    _ = await inbox.evaluatePendingEvents()
                }
            }
        }
    }
    public let stadeumSignIn = StadeumSignInController()
    /// The proposals shown as cards: in the agent chat, Peel's own strut's
    /// and the person's on each linked box; in a tribe, under Jamie's
    /// post; as last read (`ProposalWatch`).
    public let proposals = ProposalWatch()
    /// What the app supplies: panels, the clipboard, playback, calls, presence.
    @ObservationIgnored public let platform: Platform
    /// The web pane beside the chat, with this profile's website data.
    @ObservationIgnored public private(set) lazy var webPresenter = platform.web(profile)
    /// The agent's tools, memory and automations, where the platform has them.
    public var agentHost: (any AgentHost)? { platform.agent }

    /// The app's own account keeps its words in the Keychain. Launching with
    /// `-profile <name>` opens a development profile instead, whose words sit in
    /// a plain file; the window says so.
    public private(set) var profile: Profile?
    public private(set) var engine: Engine?
    /// The wallet apps' pages pay through, open with the account
    /// (`AppModel+Wallet`, docs/app-wallet.md).
    public internal(set) var wallet: WalletHost?
    /// What the person granted apps' pages: Connected apps.
    public internal(set) var walletConnections: [WalletConnection] = []
    /// The public apps opened here, last opened first: Apps' "Apps you
    /// opened" (`AppModel+OpenedApps`).
    public internal(set) var openedApps: [OpenedPublicApp] = []
    /// What the person decided about sites asking for their location:
    /// You › Site permissions (`AppModel+SiteLocation`).
    public internal(set) var siteLocations: [SiteLocationGrant] = []
    /// What the person decided about sites asking for camera or microphone:
    /// You › Site permissions (`AppModel+SitePermission`).
    public internal(set) var sitePermissions: [SitePermissionGrant] = []
    /// The pages that hear the wallet's notifications (`listenToWallet`).
    @ObservationIgnored var walletListeners: [UUID: @MainActor (WalletPush) -> Void] = [:]
    /// The account's agent on this Mac (`AppModel+Agent`), open with the
    /// account: its model, name and rules, and the earlier local chat.
    public var agent: AgentSession?
    /// The agent's own contact, whose DM is the agent chat
    /// (docs/agent-on-strut.md, "One conversation"), set by the Mac app; on
    /// the phone always the account's agent. Nil until the agent has its own
    /// account, and the agent chat is the local one (`Destination.agent`),
    /// read only, with its set-up.
    public var agentContact: String? {
        didSet { if agentContact != oldValue { followAgentChat() } }
    }

    /// The agent's DM, once its contact is a chat here: the agent's one row,
    /// never a direct message beside it, and where `.agent` opens.
    public private(set) var agentChat: String?

    /// The agent's name following the alias its contact carries
    /// (`AgentNameFollow`).
    var agentNameFollow = AgentNameFollow()

    /// The person renamed the agent here: its contact's alias, which follows
    /// when the bridge speaks under the new name, must not undo it meanwhile.
    public func agentWasRenamed(to name: String) { agentNameFollow.renamed(to: name) }

    /// Your message the agent is still answering in its open DM
    /// (`AgentDM.unanswered`), worked out with its rows; nil over a jump's
    /// window, which may stop between your message and its reply.
    public private(set) var agentUnanswered: Message?

    /// Where the agent's row goes: its DM while that is the agent chat.
    public var agentDestination: Destination { agentChat.map(Destination.chat) ?? .agent }

    /// The agent's DM as the agent chat, both ways: the agent chat open when
    /// its DM comes is the DM; the DM open when it stops being the agent
    /// chat (the brain moved off this Mac) is the agent chat again.
    /// The agent's contact once it is a chat here: ready, for the phone's agent row.
    static func agentChat(contact: String?, in conversations: [Conversation]) -> String? {
        contact.flatMap { contact in conversations.contains { $0.chat == contact } ? contact : nil }
    }

    /// The agent takes the name its contact's alias gives: the account is the
    /// one source of the name (the alias comes only from the contact's own
    /// signed messages, `Storage.apply`'s `trustSender`).
    private func followAgentAlias(_ rows: [Conversation]) {
        guard let agent, let chat = agentChat, let row = rows.first(where: { $0.chat == chat }) else { return }
        if let name = agentNameFollow.name(forAlias: row.alias, current: agent.name, defaultName: AgentSession.defaultName) {
            try? agent.rename(name)
        }
    }

    private func followAgentChat() {
        let chat = Self.agentChat(contact: agentContact, in: conversations)
        if chat != agentChat {
            let old = agentChat
            agentChat = chat
            if chat == nil { agentUnanswered = nil }
            // Not as the account closes, which takes the agent first.
            if let old, agent != nil, destination == .chat(old) { destination = .agent }
            // The same for where the rail's Chats goes back to.
            if let old, agent != nil, chatsReturn == .chat(old) { chatsReturn = .agent }
            if selectedChat == chat || selectedChat == old { rebuildChatRows() }
        }
        if destination == .agent, let agentChat { destination = .chat(agentChat) }
    }
    /// Where the Connect panel is open from, if it is.
    public var agentConnectFrom: AgentConnectSource?
    /// The Account category shown, kept while Account is closed (`openAccount`).
    public var accountPage = AccountPage.profile
    /// The chat last open, for the Mac rail's Chats (`openChats`).
    private var chatsReturn: Destination?
    /// What was open in Apps last, the store or an app, for the Mac rail's Apps (`openApps`).
    private var appsReturn: Destination?
    private var messagesTask: Task<Void, Never>?
    private var threadTask: Task<Void, Never>?
    private var pinTask: Task<Void, Never>?
    /// The open account's observations and event loop, cancelled when it closes.
    /// Their loops skip what a stream still hands over after that.
    private var accountTasks: [Task<Void, Never>] = []
    /// When the person last used Peel: the PIN entered, then each key press,
    /// click or scroll in its windows (`noteActivity`). The PIN timeout
    /// counts from here; on the iPhone the PIN is kept until it runs out
    /// (`RememberedPIN`).
    @ObservationIgnored private var lastActiveAt: Date?
    /// When Peel last went to the background (not merely inactive), until it is back.
    @ObservationIgnored var leftForegroundAt: Date?
    /// The lock screen is Face ID's check (`BiometricUnlock`), not the PIN's: within
    /// the timeout, a face opens Peel with the kept PIN; typing the PIN still does.
    public internal(set) var lockOffersBiometrics = false

    /// When the iPhone asks for the PIN (`PINTimeout`): 0 every time Peel
    /// opens (at launch and back from the background), hours without use, or
    /// `never`. The Mac asks at launch only (`Platform.locksOnlyAtLaunch`).
    /// A preference of the account; one never set takes the `pinTimeoutHours`
    /// default earlier builds read, else `PINTimeout.unsetDefault`.
    public private(set) var pinTimeoutHours = PINTimeout.unsetDefault

    public convenience init(platform: Platform) {
        var resolved: Profile?
        var initialNotice: String?
        do {
            if let development = UserDefaults.standard.string(forKey: "profile") {
                resolved = try Profile(name: development, kind: .development)
            } else {
                resolved = try Profile(name: "default", kind: .app)
            }
        } catch {
            initialNotice = PeelError.noted(error)
        }
        // A reinstall finds the Keychain of the app that was deleted: clear it before the profile is used.
        #if canImport(Security)
        if let resolved { FreshInstall.run(profile: resolved, wiper: SystemKeychainWiper()) }
        #endif
        self.init(platform: platform, profile: resolved, initialNotice: initialNotice)
    }

    init(platform: Platform, profile: Profile?, initialNotice: String? = nil) {
        self.platform = platform
        notifier = Notifier(presence: platform.presence)
        calls = CallStore(provider: platform.calls)
        talk = TalkStore(provider: platform.calls)
        self.profile = profile
        self.notice = initialNotice
        talk.developmentHome = profile.flatMap { TalkHome.development(for: $0) }
        // One call at a time: Talk and a group call each wait for the other.
        talk.otherCall = { [weak self] in self?.calls.call?.title }
        talk.groupCallsLeft = { [weak self] in await self?.calls.leaving?.value }
        // A box's Talk call starts as its member, with the token `Boxes` keeps (docs/box-talk.md).
        talk.start = { [boxes] home, voice in
            home.isBox ? try await boxes.talk(home, voice: voice) : try await home.startCall(voice: voice)
        }
        calls.busy = { [weak self] in self?.talk.isOn == true ? String(localized: "Hang up the call with Jamie first.", table: "Shared") : nil }
        // The dev setting's `-talkAtLaunch YES`: the call starts as Peel opens,
        // with or without an account (docs/talk.md).
        if let home = talk.developmentHome, UserDefaults.standard.bool(forKey: "talkAtLaunch") { talk.talk(to: home) }
        notifier.model = self
        proposals.boxes = boxes
        // The phone draws a tribe's proposal cards alone: no lists to poll (docs/box-proposals.md, D6).
        proposals.listsPending = agentHost != nil
        proposals.inFront = { [weak self] in self?.platform.presence.isFrontmost ?? false }
        calls.chatTitle = { [weak self] chat in self?.chatTitle(chat) ?? String(localized: "Call", table: "Shared") }
        calls.boxCall = { [weak self] box, link, record in
            guard let self else { throw PeelError(String(localized: "Peel is closing.", table: "Shared")) }
            try await boxes.startCall(on: box, link: link, record: record, callServer: link.server)
        }
        calls.boxTicket = { @MainActor [weak self] link, name in
            await self?.boxes.callTicket(for: link, name: name, callServer: self?.calls.server)
        }
        calls.chatNotice = { [weak self] chat, change in
            guard let self else { return }
            let notice = change(conversationNotices[chat])
            // An unchanged notice is not written, so the open chat does not redraw.
            if notice != conversationNotices[chat] { conversationNotices[chat] = notice }
        }
        money.arrived = { [weak self] receipts in
            guard let self else { return }
            notifier.moneyReceived(receipts)
            // Locked, nothing says how much, as the notification does not.
            if phase == .ready, !isLockDue { CopyFeedback.announce(String(localized: "Received \(Receipt.label(receipts))", table: "Shared")) }
        }
    }

    public var usesFileSecrets: Bool { profile?.kind == .development }

    public var selectedChat: String? { destination?.chat }

    /// The sidebar's chats as shown: Unread, then the recent tribes and
    /// direct messages, matching its search. A chat leaves Unread when it is
    /// read, as its badge clears.
    public var sidebarSections: ChatSections {
        // The agent's DM is the agent's own row, until it is unread: then
        // it is in Unread like any chat.
        let chats = agentChat.map { agent in
            readStates[agent]?.isUnread == true ? conversations : conversations.filter { $0.chat != agent }
        } ?? conversations
        return ChatSections(chats, states: readStates, layout: sidebarLayout, query: searchQuery, open: selectedChat)
    }

    /// The chat list, on the Mac and the iPhone: every chat but the agent's (Peel has its own
    /// row, first), newest first (a contact with no message by when it was added), unread ones in place, matching its search.
    public var latestChats: [Conversation] {
        let query = searchQuery.trimmingCharacters(in: .whitespaces)
        let shown = conversations.filter { $0.chat != agentChat && ChatSections.matches($0.name, query: query) }
        return shown
    }

    /// Go › Next (⌥⇧↓) or Previous (⌥⇧↑) Unread Chat: the next unread
    /// chat as the chat list shows them (Peel's row first, then newest
    /// first), going round. From anywhere in the main window, as ⌘F
    /// (`takesCommands`).
    public func openUnread(by offset: Int) {
        let shown = (agentChat.map { [$0] } ?? []) + latestChats.map(\.chat)
        let unread = shown.filter { readStates[$0]?.isUnread == true }
        guard takesCommands, let chat = ChatSections.step(unread, from: selectedChat, by: offset) else { return }
        destination = .chat(chat)
    }

    /// Account, at one of its categories: the agent chat's gear, a Peel Home
    /// link, the dictation offer.
    public func openAccount(_ page: AccountPage) {
        accountPage = page
        destination = .account
    }

    /// The Mac rail's Chats: what was last open in it (a chat, Mentions or
    /// Threads), unless it went meanwhile;
    /// none open (the empty start) when there was none.
    public func openChats() {
        switch chatsReturn {
        case .chat(let chat)? where !conversations.contains(where: { $0.chat == chat }): destination = nil
        case .agent? where agent == nil: destination = nil
        default: destination = chatsReturn
        }
    }

    /// The Mac rail's Apps (⌘2): the app last open there, unless it is no
    /// longer listed; else the store (Tom, 2026-11-27).
    public func openApps() {
        let listed: Bool
        switch appsReturn {
        case .app(let peer, let name)?: listed = localApps.apps.contains { $0.id == WorkspaceApp.id(peer: peer, name: name) }
        case .boxApp(let box, let name)?: listed = boxes.app(on: box, name: name) != nil
        default: listed = false
        }
        destination = listed ? appsReturn : .apps
    }

    /// The open account's database while it is unlocked; nil when locked,
    /// though locking leaves the engine open, or when no account is open.
    /// What may be read or written for the person outside the main window
    /// (the Mac's Dictation History).
    public var unlockedStorage: Storage? {
        phase == .ready && !isLockDue ? engine?.storage : nil
    }

    /// Whether a menu command may act on the main window: unlocked, the
    /// main window key (not the call window or a Peel panel), no Peel menu
    /// or panel and no image viewer up.
    /// Checked in the action, never through `.disabled`, which a command
    /// does not follow (#131).
    public var takesCommands: Bool {
        guard phase == .ready, !isLockDue, viewer == nil, let presenter = mainPresenter,
              !presenter.anythingOpen else { return false }
        return presenter.hostsKeyWindow
    }

    public var selectedConversation: Conversation? {
        conversations.first { $0.chat == selectedChat }
    }

    /// Every tribe's details by pubkey, joined or left: price, description,
    /// the pin, whether this account owns it.
    public private(set) var tribes: [String: Tribe] = [:]
    /// Tribes linked in messages, by link, as their cards last read them.
    public private(set) var linkedTribes: [TribeLink: LinkedTribe] = [:]
    /// Each tribe's members as last read (`tribeMembers`), for the counts
    /// shown outside the Members panel (`TribeMembers.countLabel`).
    public internal(set) var knownMembers: [String: TribeMembers] = [:]
    @ObservationIgnored private var readingMembers: Set<String> = []
    /// The join requests being answered, by the request's uuid, each with
    /// the answer on its way (true to approve), as the engine last said
    /// (`Engine.joinAnswersSent`): the owner's own, and Peel's for Jamie.
    /// A request's row shows it in place of its buttons until the tribe's
    /// copy of the answer comes.
    public private(set) var joinAnswers: [String: Bool] = [:]
    /// Jamie's approvals and marks this session (`approveJamie`, `markJamie`).
    @ObservationIgnored var jamieApprovals = JamieApprovals()
    /// The sweep that keeps Jamie knowing who is speaking (`markLinkedJamies`).
    @ObservationIgnored let jamieSweep = JamieSweep()
    /// What marking Jamie to know who is speaking said this session, by
    /// tribe, for its Jamie row (`markJamie`, `markLinkedJamies`).
    public internal(set) var jamieMarkNotes: [String: String] = [:]
    /// The open tribe's pinned message, read from storage however old.
    public private(set) var pinnedMessage: Message?
    /// Invites made here by code, and those still waiting to be used,
    /// newest first.
    public private(set) var invites: [String: InviteRecord] = [:]
    public private(set) var pendingInvites: [InviteRecord] = []

    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var fetchTask: Task<Bool, Never>?
    /// The connection was closed after a background fetch; it comes back when
    /// the app does.
    @ObservationIgnored private var needsReconnect = false
    /// The ping and catch-up made as the app comes to the front, while one runs.
    @ObservationIgnored private var verifyTask: Task<Void, Never>?

    /// Joins a start in flight, so a background start and the one at launch
    /// or tap never open the account twice.
    public func start() async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { await self.performStart() }
        startTask = task
        await task.value
        startTask = nil
    }

    private func performStart() async {
        guard phase == .loading, let profile else { return }
        Diagnostics.setAction(.launch)
        defer { Diagnostics.setAction(.other) }
        // Words with no database are what a deleted app left in the Keychain: start over.
        if FreshInstall.clearLeftovers(of: profile) {
            phase = .onboarding
            return
        }
        guard profile.hasAccount else {
            phase = .onboarding
            return
        }
        guard !profile.requiresPIN else {
            if await openWithRememberedPIN() { return }
            // Left from a session that ended without locking.
            notifier.removeAllDelivered()
            Diagnostics.recordLock(.coldLaunch)
            lockOffersBiometrics = false
            phase = .locked
            return
        }
        do {
            try await open(profile, pin: "")
            enterApp()
        } catch {
            notice = PeelError.noted(error, couldNot: String(localized: "open the account", table: "Shared"))
            phase = .onboarding
        }
    }

    /// A push was received: connects if needed and waits (at most 25 seconds,
    /// inside the ~30 the system gives) for the catch-up, so the messages are
    /// stored when the push is tapped. A second caller joins the one in flight.
    /// A PIN-locked account is not opened. Returns whether the account was reached.
    public func fetchInBackground() async -> Bool {
        if let fetchTask { return await fetchTask.value }
        let task = Task { await self.performBackgroundFetch() }
        fetchTask = task
        let result = await task.value
        fetchTask = nil
        return result
    }

    private func performBackgroundFetch() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(25)
        if phase == .loading {
            // Locked accounts cannot be opened here, and `start()` would clear
            // the delivered notifications.
            guard profile?.hasAccount == true, profile?.requiresPIN == false else { return false }
            await start()
        }
        guard phase == .ready, let engine else { return false }
        // A connection that looks up may be dead, and one the app was away from is not trusted:
        // the engine verifies it or rebuilds it (`appBecameActive`); it counts as reached once connected.
        var wasOffline = connection != .connected
        await engine.appBecameActive(reason: .push)
        if await engine.connection != .connected { wasOffline = true }
        var reached = !wasOffline
        if wasOffline {
            while await engine.connection != .connected, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            reached = await engine.connection == .connected
        }
        if reached {
            // Catch-up starts as the connection comes up; give it a moment to begin.
            try? await Task.sleep(for: .seconds(1))
            while await engine.isSyncingHistory, ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // Only a connection this fetch brought up is closed again, and never
        // when the app came to the front (a tap): that one carries on.
        if wasOffline, !isFrontmost {
            await engine.disconnect()
            needsReconnect = true
            if isFrontmost {
                needsReconnect = false
                await engine.start()
            }
        }
        return reached
    }

    /// Opens the account with its PIN at launch, or lets the user back in after
    /// the PIN timeout. Throws `SecretStoreFailure.wrongPIN` for a wrong PIN.
    public func unlock(pin: String) async throws {
        guard let profile else { return }
        if engine == nil {
            try await open(profile, pin: pin)
        } else {
            // Checking the PIN means deriving its key, which is slow on purpose.
            try await Task.detached { try profile.verifyPIN(pin) }.value
        }
        rememberPIN(pin)
        enterApp()
    }

    /// The PIN kept while its timeout has not run out (the iPhone): Peel opens
    /// with it, or, when Face ID is on, the lock screen asks for a face. False
    /// when none is kept or it cannot be read (the phone was locked: a launch in
    /// the background for a push, tried again as Peel comes to the front).
    private func openWithRememberedPIN() async -> Bool {
        guard let profile, !platform.locksOnlyAtLaunch, let pin = profile.rememberedPIN?.pin() else { return false }
        if biometricCheckIsOn {
            Diagnostics.recordLock(.biometricCheck)
            lockOffersBiometrics = true
            phase = .locked
            return true
        }
        // Loading while it opens (slow on purpose), so the keypad cannot open the account a second time.
        phase = .loading
        do {
            try await open(profile, pin: pin)
        } catch {
            if (error as? SecretStoreFailure) == .wrongPIN { profile.rememberedPIN?.forget() }
            phase = .locked
            return false
        }
        Diagnostics.recordLock(.rememberedPIN)
        enterApp()
        return true
    }

    /// Keeps a PIN just entered for the next launch, while the timeout allows
    /// (the iPhone; "When Peel opens" keeps none). After `open`, which reads
    /// the timeout from the account.
    func rememberPIN(_ pin: String) {
        guard !platform.locksOnlyAtLaunch, profile?.requiresPIN == true else { return }
        profile?.rememberedPIN?.keep(pin, activeAt: .now, timeoutHours: pinTimeoutHours)
    }

    /// Face ID is on here, and the device can still ask for a face.
    var biometricCheckIsOn: Bool {
        biometryName != nil && profile?.biometrics?.isOn == true
    }

    /// Removes the account's words and data from this Mac, for when the PIN is
    /// lost. The account itself lives on and can be restored from its words.
    /// If removing fails part-way, the app starts over from whatever is left:
    /// the lock screen while the words remain, onboarding once they are gone.
    public func forgetAccount() async throws {
        guard let profile else { return }
        // Before anything is wiped: the server stops pushing to this install.
        await releaseWithServer()
        await engine?.close()
        engine = nil
        resetAccountState()
        await webPresenter.forgetWebsiteData()
        do {
            // What the agent remembered and the automations it ran go too.
            try agentHost?.forget(profile)
            try profile.delete()
            phase = .onboarding
        } catch {
            phase = .loading
            await start()
            notice = PeelError.noted(error, couldNot: String(localized: "forget the account", table: "Shared"))
            throw error
        }
    }

    // MARK: Account screen

    /// The name others see on the messages sent from now on. The engine's
    /// `.profile` event updates `myAlias`.
    public func setName(_ name: String) async throws {
        try await signedIn().setAlias(name)
    }

    public func removePhoto() async throws {
        try await signedIn().setPhotoURL("")
    }

    /// Works the rows out again when who they name changed (your profile,
    /// the contact), not only when the messages did.
    public func rebuildRows() {
        rebuildChatRows()
        rebuildThreadRows()
    }

    private func rebuildChatRows() {
        guard let chat = selectedChat else { return chatRows = [] }
        var messages = timeline.messages
        #if DEBUG
        if DebugLongMessage.isOn, timelineReachesNewest {
            messages.append(DebugLongMessage.message(in: chat, after: messages.last))
        }
        #endif
        let rows = withSenderZones(ChatRow.rows(
            messages, threads: timeline.threads, parents: timeline.parents, boosts: timeline.boosts,
            requests: timeline.requests, purchases: timeline.purchases, inTribe: isTribe(chat), people: people(in: chat),
            callServer: calls.server, newAfter: newMessagesAfter(in: chat), approvals: waitingCards[chat] ?? [:],
            agentDM: chat == agentChat
        ), in: chat)
        agentUnanswered = chat == agentChat && timelineReachesNewest ? AgentDM.unanswered(in: timeline.messages) : nil
        // Setting the same rows still redraws the list and diffs every row.
        // Recent calls age with the clock, so they are looked at again anyway.
        TimelineLog.log("\(TimelineLog.tag(chat)) rows built: \(rows.count) (changed \(rows != chatRows)), "
            + "new messages at \(rows.firstIndex(where: \.startsNew).map { "\($0)" } ?? "none")")
        if rows != chatRows { chatRows = rows } else { calls.refreshRecent(from: rows) }
    }

    private func rebuildThreadRows() {
        guard let open = openThread, let thread else { return threadRows = [] }
        let rows = withSenderZones(ChatRow.rows(
            thread.messages, parents: thread.parents, boosts: thread.boosts, purchases: thread.purchases,
            inTribe: isTribe(open.chat), people: people(in: open.chat), callServer: calls.server,
            threadRoot: open.uuid, original: thread.original,
            newAfter: newMessagesAfter(in: open.chat)
        ), in: open.chat)
        if rows != threadRows { threadRows = rows }
    }

    private func newMessagesAfter(in chat: String) -> Int64? {
        newMessages?.chat == chat ? newMessages?.after : nil
    }

    /// You, as the sidebar, Account, member lists and rows name you.
    public var me: Sender { Sender(alias: myAlias, photoURL: myPhotoURL, hue: myHue, isMe: true) }

    /// You in `chat`: as you appear in a tribe where you set your own name
    /// or photo (`Tribe.myAlias`, `myPhotoURL`), else `me`.
    public func me(in chat: String) -> Sender {
        guard let tribe = tribes[chat] else { return me }
        return Sender(alias: tribe.myAlias ?? myAlias, photoURL: tribe.myPhotoURL ?? myPhotoURL, hue: myHue, isMe: true)
    }

    /// You and the contact, as a chat's rows name them.
    public func people(in chat: String) -> ChatRow.People {
        people(in: chat, conversation: conversations.first { $0.chat == chat })
    }

    /// The same, with the chat's conversation already found.
    public func people(in chat: String, conversation: Conversation?) -> ChatRow.People {
        ChatRow.People(
            me: me(in: chat),
            contact: Sender(alias: conversation?.name, photoURL: conversation?.photoURL,
                            hue: hue(pubkey: chat, alias: nil, inTribe: false)),
            colours: syncedColours
        )
    }

    public func isTribe(_ chat: String) -> Bool {
        conversations.first { $0.chat == chat }?.isTribe ?? false
    }

    /// Uploads a picture from this Mac and makes it the photo.
    public func uploadPhoto(_ file: URL) async throws {
        try await signedIn().uploadPhoto(file)
    }

    /// Uploads a picture from this Mac for a tribe's image; returns its link.
    public func uploadPicture(_ file: URL) async throws -> String {
        try await signedIn().uploadPicture(file)
    }

    /// Asks for a picture, beside the window.
    public func choosePicture() -> URL? {
        platform.files.open(prompt: String(localized: "Choose", table: "Shared"), multiple: false, directories: false, types: [.image])?.first
    }

    /// The twelve words, after the PIN. Nothing here keeps or logs them.
    public func revealWords(pin: String) async throws -> [String] {
        guard let profile else { throw PeelError("no profile") }
        return try await Task.detached { try profile.words(pin: pin) }.value
    }

    /// Records that the words were written down when `answers` (typed back,
    /// by position) match `words`, the account's own as shown. Throws
    /// `Engine.Failure.wrongWords` naming the positions that differ.
    public func confirmWords(_ answers: [Int: String], of words: [String]) async throws {
        try await signedIn().confirmWords(answers, mnemonic: words.joined(separator: " "))
        wordsConfirmed = true
    }

    /// What the account holds, for Forget on the lock screen: the open
    /// account's balance, or before it opens the one last stored.
    public func balanceBeforeForget() async -> UInt64? {
        if engine != nil { return balanceMsat }
        guard let profile else { return nil }
        return await Task.detached { profile.storedBalanceMsat() }.value
    }

    /// Reseals the words under a new PIN, typed twice.
    public func changePIN(from oldPIN: String, to newPIN: String, confirmation: String) async throws {
        guard let profile else { throw PeelError("no profile") }
        guard newPIN == confirmation else { throw PeelError(String(localized: "The new PINs don't match.", table: "Shared")) }
        try await Task.detached { try profile.changePIN(from: oldPIN, to: newPIN) }.value
    }

    public func setPINTimeout(hours: Int) async throws {
        try await signedIn().setPINTimeout(hours: hours)
        pinTimeoutHours = hours
        profile?.rememberedPIN?.timeoutChanged(to: hours)
    }

    /// Asks for the PIN again if the timeout has passed. Called when the app
    /// comes to the front, and every 30 seconds by `lockWhenIdle`.
    /// Peel came to the front: the lock if it is due, then what may have
    /// changed elsewhere meanwhile.
    public func becameActive() {
        Diagnostics.setForeground(true)
        activeLease.isForeground = true
        lockIfDue()
        lockOnReturn()
        leftForegroundAt = nil
        // Locked at a launch that could not read the kept PIN (the phone was locked then).
        if phase == .locked, engine == nil, !lockOffersBiometrics, !platform.locksOnlyAtLaunch {
            Task { _ = await openWithRememberedPIN() }
        }
        updateActiveLease()
        if needsReconnect {
            needsReconnect = false
            Task { await engine?.start() }
        }
        if phase == .ready {
            proposals.cameToFront()
            // A connection that looks alive after the app was away may be
            // dead (the bolt would be green and nothing would arrive): ping
            // it, then fetch what came, or connect again.
            // Rapid flips of the scene phase come as several foregrounds: one
            // verification at a time, the next skipped while it runs.
            // The iPhone only: the Mac is never suspended, and its keep-alive and path monitor watch it.
            if let engine, platform.suspendsInBackground, verifyTask == nil {
                verifyTask = Task { [weak self] in
                    await self?.verifyConnection(engine)
                    self?.verifyTask = nil
                }
            }
        }
        // Asked first, so the open chat's `read` goes after the ask and its
        // answer is not applied over it.
        Task {
            await engine?.refreshReadsAndMutes()
            markSelectedChatRead()
            markEverythingReadIfClear()
        }
        Task { await engine?.refreshPreferences() }
        Task { await notifier.refreshPermission() }
        checkOwnMessageStatus()
        // A download cut off or failed while away (the system ends a transfer in the background).
        retryPendingMedia()
    }

    /// Has the engine decide whether its connection can be trusted as the app comes to the
    /// front (`Engine.appBecameActive`): verified by a real round trip when it was away briefly,
    /// rebuilt when it was away long or the network changed, connected now when it is offline.
    private func verifyConnection(_ engine: Engine) async {
        await engine.appBecameActive(reason: .foreground)
    }

    /// Drops the open chat's notice if it is a stale one of the connection
    /// failing (`ConnectionNotices`).
    func dropStaleConnectionNotice(at now: Date = .now) {
        guard let chat = selectedChat else { return }
        if connectionNotices.isStale(conversationNotices[chat], in: chat, synced: connectionHealth == .synced, at: now) {
            conversationNotices[chat] = nil
        }
    }

    /// Drops every chat's stale connection notice once the connection is synced.
    func dropStaleConnectionNotices(at now: Date = .now) {
        for chat in connectionNotices.staleChats(in: conversationNotices, synced: connectionHealth == .synced, at: now) {
            conversationNotices[chat] = nil
        }
    }

    /// Asks the server, in the background, what became of the open chat's own
    /// messages it has not confirmed, so their bolts settle (rate-limited by the engine).
    private func checkOwnMessageStatus() {
        guard let chat = selectedChat else { return }
        Task { await engine?.checkOwnMessageStatus(in: chat) }
    }

    public func lockIfDue() {
        guard isLockDue else { return }
        lockForPIN(.idleTimeout)
    }

    /// Asks for the typed PIN: what notifications and the pasteboard say goes, and so
    /// does the kept PIN, so a launch before it is typed asks for it too.
    private func lockForPIN(_ reason: DiagnosticEvent.LockReason) {
        platform.pasteboard.clearSecret()
        notifier.removeAllDelivered()
        profile?.rememberedPIN?.forget()
        Diagnostics.recordLock(reason, idleSeconds: lastActiveAt.map { Int(Date.now.timeIntervalSince($0).rounded()) },
                               timeoutHours: pinTimeoutHours)
        lockOffersBiometrics = false
        phase = .locked
    }

    /// Back from the background (the iPhone): "When Peel opens" asks for the PIN
    /// every time; within the timeout, Face ID asks for a face every time when it
    /// is on. Only a real trip to the background counts: Face ID's own sheet makes
    /// Peel inactive, never backgrounded, so it cannot ask again for itself.
    private func lockOnReturn() {
        guard leftForegroundAt != nil, phase == .ready, profile?.requiresPIN == true,
              !platform.locksOnlyAtLaunch else { return }
        if pinTimeoutHours == 0 { return lockForPIN(.everyOpen) }
        guard biometricCheckIsOn else { return }
        Diagnostics.recordLock(.biometricCheck)
        lockOffersBiometrics = true
        phase = .locked
    }

    /// Peel has gone unused for the PIN timeout, though it may not have
    /// locked yet; notifications already say nothing. Never on the Mac, which
    /// asks at launch only.
    public var isLockDue: Bool {
        guard phase == .ready, profile?.requiresPIN == true, !platform.locksOnlyAtLaunch,
              pinTimeoutHours != PINTimeout.never, pinTimeoutHours > 0, let lastActiveAt else { return false }
        return Date.now.timeIntervalSince(lastActiveAt) > Double(pinTimeoutHours) * 3600
    }

    /// The person used Peel (a key, a click, a scroll in its windows). Once
    /// the lock is due, using it no longer puts the lock off.
    public func noteActivity() {
        guard phase == .ready, !isLockDue else { return }
        lastActiveAt = .now
    }

    /// Locks once Peel has gone unused for the PIN timeout, also while it
    /// stays in front (audit F7), until the task is cancelled.
    public func lockWhenIdle() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            lockIfDue()
        }
    }

    /// Peel is quitting: what notifications said must not outlive a PIN.
    public func willTerminate() {
        Diagnostics.markCleanExit()
        endActiveLeaseOnQuit()
        agentHost?.stop()
        platform.pasteboard.clearSecret()
        if profile?.requiresPIN == true { notifier.removeAllDelivered() }
    }

    /// Creates an account from an invite and returns its twelve words, to show
    /// once. The app opens when the user confirms they wrote them down. An
    /// invite that cannot sign up throws `Engine.InviteProblem`, before
    /// anything is made, for onboarding to start again.
    public func createAccount(invite input: String, name: String, pin: String) async throws -> [String] {
        guard let profile else { throw PeelError("no profile") }
        try PIN.validate(pin)
        let invite = try Engine.signupInvite(input)
        // Face ID and a kept PIN left by an account forgotten part-way.
        try? profile.biometrics?.turnOff()
        profile.rememberedPIN?.forget()
        let created = try await Account.signup(profile, invite: invite, alias: name, pin: pin)
        await attach(created.engine)
        onboardingInviteOrigin = InviteLink.appOf(input)?.origin
        rememberPIN(pin)
        return Engine.words(in: created.mnemonic)
    }

    /// Brings an account back from its twelve words, then pulls contacts and
    /// history in the background; `restoreProgress` follows it.
    public func restoreAccount(words: [String], pin: String) async throws {
        guard let profile else { throw PeelError("no profile") }
        try PIN.validate(pin)
        let mnemonic = words.joined(separator: " ")
        try? profile.biometrics?.turnOff()
        profile.rememberedPIN?.forget()
        let engine = try await Account.restore(profile, mnemonic: mnemonic, pin: pin)
        // Reset before the engine starts, so its first progress events are kept.
        restoreProgress = RestoreProgress()
        await attach(engine)
        rememberPIN(pin)
    }

    /// Resume after history stalled: the engine picks it up where it stands,
    /// or says why not (`historyFailed`).
    public func resumeHistory() async {
        try? await engine?.resumeHistory()
    }

    /// Opens the main window, from onboarding or the lock screen.
    public func enterApp() {
        lastActiveAt = .now
        lockOffersBiometrics = false
        phase = .ready
        Task { await notifier.refreshPermission() }
    }

    // MARK: Notifications

    /// Whether Peel is the app in front, where the open chat is being read.
    public var isFrontmost: Bool { platform.presence.isFrontmost }

    /// Asks the system for permission, after the offer explained it.
    public func enableNotifications() async {
        await notifier.requestPermission()
    }

    public func dismissNotificationOffer() {
        notifier.dismissOffer()
    }

    public func openNotificationSettings() {
        platform.presence.openNotificationSettings()
    }

    /// Off: notifications say only "New message".
    public func setNotificationShowsText(_ shows: Bool) async throws {
        try await signedIn().setNotificationShowsText(shows)
        notifier.showsText = shows
    }

    /// Off: images and videos wait for a button; on, they download as they show.
    public func setAutoDownloadsMedia(_ on: Bool) async throws {
        try await signedIn().setAutoDownloadsMedia(on)
        autoDownloadsMedia = on
    }

    public func setNotificationStyle(_ style: NotificationPolicy.Style) async throws {
        try await signedIn().setNotificationStyle(style)
        notifier.style = style
    }

    public func setNotificationSound(_ name: String) async throws {
        try await signedIn().setNotificationSound(name)
        notifier.sound = name
    }

    /// A click on a notification: Peel to the front with that chat open,
    /// at the message it was for, or Payments for sats received.
    public func openFromNotification(_ chat: String, messageID: Int64?) {
        platform.presence.activate()
        guard phase == .ready || phase == .locked else { return }
        if chat == Notifier.paymentsThread {
            destination = .payments
        } else if chat == Notifier.agentThread {
            destination = .agent
        } else if let message = messageID.flatMap({ try? engine?.storage.message(id: $0) }), message.chat == chat {
            focus(on: message)
        } else {
            destination = .chat(chat)
        }
    }

    /// Resolves and delivers a freshly evaluated Stadeum server alert through
    /// `ServerAlertDeliveryRouter` + `Notifier` (and `VoiceSpeaker` via `AppPresence`),
    /// recording `deliveredVia` back on the alert's `StrutMessage` node.
    public func deliverServerAlert(_ result: ServerEventIngestResult) async {
        guard result.isFresh, let engine, let inbox = serverInbox else { return }
        let globalPrefs = (try? await engine.globalServerAlertPreferences()) ?? .default
        let serverPrefs = (try? await engine.serverAlertPreferences(forHost: result.event.origin)) ?? .default
        let normalizedOrigin = InboxEnvelope.normalizeOrigin(result.event.origin)
        let serverTitle = boxes.links.first {
            InboxEnvelope.normalizeOrigin($0.url.absoluteString) == normalizedOrigin
        }?.title
        let locked = phase != .ready || isLockDue
        let decision = ServerAlertDeliveryRouter.resolve(
            event: result.event,
            globalPrefs: globalPrefs,
            serverPrefs: serverPrefs,
            serverTitle: serverTitle,
            showsText: notifier.showsText,
            isLocked: locked,
            redactedBodyPlaceholder: Notifier.hiddenServerAlertText
        )
        try? await inbox.recordDelivery(
            origin: result.event.origin,
            id: result.event.id,
            deliveredVia: decision.deliveredVia
        )
        notifier.deliverServerAlert(result.event, decision: decision)
    }

    /// Handles a tap or quick-feedback action on a Stadeum server alert notification,
    /// recording the interaction (and promoting it to the graph / Personal Concepts).
    public func handleServerAlertNotification(
        origin: String,
        id: String,
        interaction: ServerEventInteraction
    ) {
        if interaction == .opened {
            platform.presence.activate()
            if phase == .ready || phase == .locked {
                destination = .account
            }
        }
        Task { [weak self] in
            _ = try? await self?.recordServerEventInteraction(
                origin: origin,
                id: id,
                interaction: interaction
            )
        }
    }

    /// Opens a message's chat (with `inThread`, its thread panel) scrolled to
    /// it, lit for a moment. One older than the newest 200 opens a window
    /// from just before it; one deleted since opens the chat with a notice.
    /// Takes precedence over "New messages".
    public func focus(on message: Message, inThread: Bool = false) {
        let chat = message.chat
        guard let storage = engine?.storage else { return }
        // As stored now: it may have been deleted since the list was drawn.
        var current = message
        do {
            if let id = message.id {
                guard let stored = try storage.message(id: id), !stored.deleted else {
                    destination = .chat(chat)
                    conversationNotices[chat] = String(localized: "That message was deleted", table: "Shared")
                    return
                }
                current = stored
            }
        } catch {
            // Could not check; go to it as it was.
        }
        let opening = selectedChat != chat
        if !inThread, opening || !timelineShows(current),
           let limit = try? storage.timelineLimit(reaching: current), limit > Storage.pageSize,
           let start = try? storage.timelineStart(reaching: current) {
            // Before `focus`, so the list now showing never sees it.
            timelineWindow = (start, Storage.pageSize)
            if !opening { observeMessages() }
        }
        focus = FocusTarget(message: current, inThread: inThread)
        if opening {
            if inThread { pausedThread = nil }
            destination = .chat(chat)
        }
        if inThread { openThread(of: current) }
    }

    /// A jump `list` could not make (`ChatListController.jump`): in the
    /// chat's list, to the message's thread when one folds it away; else,
    /// unless a window with it is coming, the request is given up.
    public func jumpMissed(_ message: Message, in list: ComposerID, _ outcome: JumpOutcome) {
        if list.thread == nil, message.threadUUID != nil {
            focus(on: message, inThread: true)
        } else if outcome == .notLoaded, focus?.message.uuid == message.uuid {
            focus = nil
        }
    }

    /// Whether the open chat's timeline has a row for `message`: its own, or
    /// a collapsed thread's that it is the original of or a reply in.
    private func timelineShows(_ message: Message) -> Bool {
        timeline.messages.contains { $0.id == message.id }
            || message.uuid.map { timeline.threads[$0] != nil } ?? false
            || message.threadUUID.map { timeline.threads[$0] != nil } ?? false
    }

    /// The chat's list is at its bottom: a window short of the newest takes
    /// the next 200 below, keeping what is drawn; one that reaches it goes
    /// back to the newest 200, so later changes re-read only those.
    public func chatListAtBottom() {
        // Back at the newest after older pages: every change re-reads only
        // the newest page again (the rows above go until scrolled to).
        if timelineWindow == nil, newestLimit > Storage.pageSize {
            newestLimit = Storage.pageSize
            observeMessages(keepingRows: true)
        }
        guard var window = timelineWindow else { return }
        if timelineReachesNewest { return showNewest() }
        window.limit += Storage.pageSize
        timelineWindow = window
        observeMessages(keepingRows: true)
    }

    /// A page of older messages above the open chat's newest (the
    /// iPhone's list asks as it nears its top), keeping what is drawn.
    public func loadOlder() {
        guard mayHaveOlder else { return }
        newestLimit += Storage.pageSize
        loadingOlder = true
        observeMessages(keepingRows: true)
    }

    /// The open chat's newest messages, leaving a window for a jump.
    public func showNewest() {
        guard timelineWindow != nil else { return }
        timelineWindow = nil
        // The list made again with them opens at the newest.
        if let chat = selectedChat { listAnchors[.chat(chat)] = .newest }
        observeMessages()
    }

    /// Where the list of `list`'s rows stood when last still, if it has been shown.
    public func anchor(of list: ComposerID) -> ListAnchor? {
        listAnchors[list]
    }

    /// The list of `list`'s rows came to rest at `anchor`. The chat's own
    /// list at its newest has read past "New messages".
    public func keep(_ anchor: ListAnchor, of list: ComposerID) {
        listAnchors[list] = anchor
        if anchor == .newest, !newMessagesReached, case .chat(let chat) = list, newMessages?.chat == chat {
            newMessagesReached = true
        }
    }

    /// Whether a list of `chat`'s rows made now opens at "New messages":
    /// not once the chat's list has stood at its newest since it was placed.
    public func opensAtNewMessages(in chat: String) -> Bool {
        newMessages?.chat == chat && newMessages?.after != nil && !newMessagesReached
    }

    public func resend(_ message: Message) async {
        guard let id = message.id else { return }
        await attempt(String(localized: "send again", table: "Shared"), in: message.chat) { try await $0.resend(messageID: id) }
    }

    /// Deletes a message for everyone; a refusal shows in its chat.
    public func delete(_ message: Message) async {
        guard let id = message.id else { return }
        await attempt(String(localized: "delete", table: "Shared"), in: message.chat) { try await $0.deleteMessage(id: id) }
    }

    public func discard(_ message: Message) async {
        guard let id = message.id else { return }
        await attempt(String(localized: "discard", table: "Shared"), in: message.chat) { try await $0.discard(messageID: id) }
    }

    /// Records `error` as `chat`'s notice, marking transient connection failures
    /// so they clear automatically once Peel is synced again.
    func showConversationError(_ error: any Error, couldNot action: String, in chat: String) {
        let shown = PeelError.noted(error, couldNot: action)
        conversationNotices[chat] = shown
        connectionNotices.noted(shown: shown, in: chat, transient: PeelError.isConnectionFailure(error))
    }

    /// Runs an action on one chat; a failure shows above that chat's
    /// composer. Returns whether it succeeded.
    @discardableResult
    public func attempt(_ what: String, in chat: String, _ action: (Engine) async throws -> Void) async -> Bool {
        guard let engine else { return false }
        conversationNotices[chat] = nil
        do {
            try await action(engine)
            return true
        } catch {
            showConversationError(error, couldNot: what, in: chat)
            return false
        }
    }

    public func dismissNotice(in chat: String) {
        calls.noticeDismissed(in: chat)
        conversationNotices[chat] = nil
    }

    public func setMute(_ chat: String, _ level: MuteLevel) async {
        await attempt(String(localized: "change notifications", table: "Shared"), in: chat) { try await $0.setMute(chat, level: level) }
    }

    /// The connection panel's action: ping online, skip the retry wait offline.
    public func checkConnection() async {
        guard !checkingConnection, connection != .connecting, let engine else { return }
        checkingConnection = true
        defer { checkingConnection = false }
        if connection == .connected {
            _ = await engine.checkConnection()
        } else {
            await engine.reconnectNow()
        }
    }

    public func reconnectNow() async {
        await engine?.reconnectNow()
    }

    /// Pull to refresh: not connected, reconnect now and wait up to five
    /// seconds for it; connected, catch up from where history stands,
    /// unless history is already being asked for (a restore or a
    /// catch-up running), which asking again would only repeat.
    public func refresh() async {
        Diagnostics.setAction(.sync)
        defer { Diagnostics.setAction(.other) }
        guard connection == .connected else {
            await reconnectNow()
            for _ in 0..<20 where connection != .connected && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
            }
            return
        }
        guard let engine, await !engine.isSyncingHistory else { return }
        await resumeHistory()
    }

    /// Marks the open chat read while the window is in front, so a message that
    /// arrives while you look at it never shows as unread.
    public func markSelectedChatRead() {
        guard let chat = selectedChat else { return }
        noteNewMessages(in: chat)
        guard isFrontmost, phase == .ready, keepsUnread != chat else { return }
        notifier.removeDelivered(in: [chat])
        // Behind, not only unread: the official apps count what Peel does not.
        guard let engine, let state = readStates[chat], state.isBehind || state.isNew else { return }
        Task {
            do {
                try await engine.markRead(chat)
            } catch {
                showConversationError(error, couldNot: String(localized: "mark as read", table: "Shared"), in: chat)
            }
        }
    }

    /// Once per opening, as soon as the chat's read state is known and
    /// before it is marked read: where "New messages" goes.
    private func noteNewMessages(in chat: String) {
        guard newMessages?.chat != chat, let state = readStates[chat] else { return }
        newMessages = (chat, state.unread > 0 ? state.lastRead ?? -1 : nil)
        // Rows not loaded yet are built with it when they arrive.
        if newMessages?.after != nil, !timeline.messages.isEmpty { rebuildRows() }
    }

    /// Marks a chat unread from one message on, or from its newest incoming
    /// message. On the open chat it then stays unread while you look, with
    /// "New messages" moved to where it now starts.
    public func markUnread(_ chat: String, from message: Message? = nil) async {
        let open = chat == selectedChat
        if open { keepsUnread = chat }
        var marker: Int64?
        let done = await attempt(String(localized: "mark as unread", table: "Shared"), in: chat) { engine in
            marker = try await engine.markUnread(chat, fromServerIndex: message?.serverIndex)
        }
        // Left and came back meanwhile: the hold has ended, so has this.
        guard open, keepsUnread == chat else { return }
        if done {
            newMessages = (chat, marker)
            rebuildRows()
        } else {
            keepsUnread = nil
        }
    }

    /// The open chat's list reached its bottom: a chat kept unread is read now.
    public func reachedBottom(of chat: String) {
        guard keepsUnread == chat else { return }
        keepsUnread = nil
        markSelectedChatRead()
    }

    /// Sending reads the chat (the server moves its marker too); "New
    /// messages" has done its job.
    public func sent(in chat: String) {
        if keepsUnread == chat { keepsUnread = nil }
        // What you sent is at the newest, which a jump's window may stop short of.
        if chat == selectedChat { showNewest() }
        // The sent message's row rebuilds the rest without it.
        if newMessages?.chat == chat { newMessages = (chat, nil) }
    }

    /// What a tribe link points to, to show before paying to join.
    public func previewTribe(_ link: String) async throws -> TribeInfo {
        guard let engine else { throw PeelError("not signed in") }
        return try await engine.tribeInfo(link: link)
    }

    /// Opens the tribe a link names, inside Peel (`TribeRoute`): its chat when this account is in it, else
    /// the Join form with the link filled in (`joiningTribeLink`), which looks up the price and waits for the
    /// person's tap. The one place a tapped link, a card and an opened `peel://tribe` link go through.
    /// False when `text` is not a tribe link.
    @discardableResult
    public func openTribeLink(_ text: String) -> Bool {
        guard let route = TribeRoute.decide(text, tribes: tribes) else { return false }
        switch route {
        case .open(let pubkey): destination = .chat(pubkey)
        case .join(let link): joiningTribeLink = link
        }
        return true
    }

    /// Reads a tribe linked in a message for its card, once per link
    /// (`Engine.linkedTribeInfo`: only from the account's own tribes host).
    /// `again` reads a failed one again.
    public func loadLinkedTribe(_ link: TribeLink, again: Bool = false) async {
        guard let engine, linkedTribes[link] == nil || again && linkedTribes[link]?.problem != nil else { return }
        // A long scroll through shared links stays bounded.
        if linkedTribes.count >= 200 { linkedTribes = linkedTribes.filter { $0.value == .loading } }
        linkedTribes[link] = .loading
        let read: LinkedTribe
        do {
            read = try await engine.linkedTribeInfo(link).map(LinkedTribe.loaded) ?? .elsewhere
        } catch Engine.Failure.tribeDeleted {
            read = .deleted
        } catch {
            read = .failed(PeelError.noted(error))
        }
        // Not for an account switched to meanwhile.
        if self.engine === engine { linkedTribes[link] = read }
    }

    /// Joins a tribe from its link, paying only the price shown, through the
    /// engine's payment checks, and opens it.
    public func joinTribe(_ link: String, agreedJoinMsat: UInt64, confirmedMsat: UInt64?) async -> PaymentOutcome {
        Diagnostics.setAction(.tribeJoin)
        defer { Diagnostics.setAction(.other) }
        return await pay("join tribe") {
            let tribe = try await $0.joinTribe(link: link, agreedJoinMsat: agreedJoinMsat, confirmedMsat: confirmedMsat)
            destination = .chat(tribe.pubkey)
        }
    }

    public func tribeMembers(_ pubkey: String) async throws -> TribeMembers {
        let members = try await signedIn().tribeMembers(pubkey)
        knownMembers[pubkey] = members
        return members
    }

    /// A tribe's members for a link card's count: read again each time for
    /// a member (who has posted, stored here), but asked of the tribes
    /// server only once a session for the owner, and never twice at once.
    public func loadKnownMembers(_ pubkey: String) async {
        guard knownMembers[pubkey] == nil || tribes[pubkey]?.isOwner != true,
              readingMembers.insert(pubkey).inserted else { return }
        defer { readingMembers.remove(pubkey) }
        _ = try? await tribeMembers(pubkey)
    }

    /// Creates a tribe owned by this account and opens it.
    public func createTribe(_ settings: TribeSettings) async throws {
        let tribe = try await signedIn().createTribe(settings)
        destination = .chat(tribe.pubkey)
    }

    public func tribeSettings(_ pubkey: String) async throws -> TribeSettings {
        try await signedIn().tribeSettings(pubkey)
    }

    public func updateTribe(_ pubkey: String, _ settings: TribeSettings) async throws {
        try await signedIn().updateTribe(pubkey, settings: settings)
    }

    public func tribeDetails(_ pubkey: String) async throws -> TribeDetails {
        try await signedIn().tribeDetails(pubkey)
    }

    /// How you appear in one tribe; nil or empty is your account's own.
    public func setTribeIdentity(_ pubkey: String, alias: String?, photoURL: String?) async throws {
        try await signedIn().setTribeIdentity(pubkey, alias: alias, photoURL: photoURL)
    }

    public func deleteTribe(_ pubkey: String) async throws {
        try await signedIn().deleteTribe(pubkey)
        calls.forgetStartSettings(in: pubkey)
        if pausedThread?.chat == pubkey { pausedThread = nil }
        if selectedChat == pubkey { destination = nil }
    }

    public func kick(_ member: String, from pubkey: String) async throws {
        try await signedIn().kickMember(member, from: pubkey)
    }

    public func answerJoinRequest(in pubkey: String, _ request: Engine.JoinRequest, approve: Bool) async throws {
        let engine = try signedIn()
        do {
            try await engine.answerJoinRequest(in: pubkey, request, approve: approve)
        } catch {
            await readJoinAnswers(from: engine)
            throw error
        }
        await readJoinAnswers(from: engine)
    }

    /// Answers a request shown in the open tribe; a failure shows above its
    /// composer. Returns whether the answer went out. A request already
    /// being answered (Peel approving Jamie by itself, a moment before the
    /// click) is no failure: its row now says so (`joinAnswers`).
    public func answerJoinRequest(_ message: Message, approve: Bool) async -> Bool {
        guard let uuid = message.uuid, let engine else { return false }
        conversationNotices[message.chat] = nil
        do {
            try await answerJoinRequest(in: message.chat, .message(uuid: uuid), approve: approve)
            return true
        } catch {
            if case Engine.Failure.alreadyAnswered = error, self.engine === engine, joinAnswers[uuid] != nil { return false }
            showConversationError(
                error, couldNot: approve ? String(localized: "approve", table: "Shared") : String(localized: "decline", table: "Shared"),
                in: message.chat)
            return false
        }
    }

    /// Takes what the engine says of the answers on their way
    /// (`Engine.joinAnswersSent`), after each one sent or refused.
    func readJoinAnswers(from engine: Engine) async {
        let sent = await engine.joinAnswersSent
        if self.engine === engine { joinAnswers = sent }
    }

    /// Pins a message (by uuid) for every member, or unpins with nil.
    public func pin(_ uuid: String?, in pubkey: String) async {
        await attempt(uuid == nil ? String(localized: "unpin", table: "Shared") : String(localized: "pin", table: "Shared"), in: pubkey) { try await $0.pinMessage(uuid, in: pubkey) }
    }

    /// Who can be @mentioned in a tribe, read off the main thread.
    public func mentionCandidates(in pubkey: String) async -> [TribeMember] {
        guard let storage = engine?.storage else { return [] }
        return await Task.detached { (try? storage.mentionCandidates(in: pubkey)) ?? [] }.value
    }

    /// Tribe messages that mention this account, newest first, as they change.
    /// Followed only while the Mentions list is open.
    public func mentionUpdates() -> (some AsyncSequence<[Message], any Error>)? {
        engine?.storage.mentions()
    }

    /// This account's key, which names it on a tribe's member list.
    public var myPubkey: String? {
        myContactInfo?.split(separator: "_").first.map(String.init)
    }

    /// What a mention of you (a gold chip) looks like in `chat`
    /// (`ownMentionAliases`).
    public func mentionAliases(in chat: String) -> Set<String> {
        tribeMentionAliases[chat] ?? plainMentionAliases
    }

    /// A tribe moved to a new key, and the engine filed its chat under the
    /// new one: what is open in it, drafted in it or known of its members
    /// follows. The rest comes from storage.
    func tribeMoved(from old: String, to new: String) {
        if destination == .chat(old) { destination = .chat(new) }
        if chatsReturn == .chat(old) { chatsReturn = .chat(new) }
        if let thread = openThread, thread.chat == old { openThread = ThreadRef(chat: new, uuid: thread.uuid) }
        for (id, draft) in drafts where id.chat == old {
            drafts[id] = nil
            if case .thread(let thread) = id {
                drafts[.thread(ThreadRef(chat: new, uuid: thread.uuid))] = draft
            } else {
                drafts[.chat(new)] = draft
            }
        }
        if let members = knownMembers.removeValue(forKey: old) { knownMembers[new] = members }
        proposals.tribeMoved(from: old, to: new)
    }

    private func refreshMentionAliases() {
        guard let name = myAlias?.nilIfEmpty else {
            (tribeMentionAliases, plainMentionAliases) = ([:], [])
            return
        }
        let own = tribes.values.filter { $0.myAlias != nil }.map(\.pubkey)
        tribeMentionAliases = Dictionary(uniqueKeysWithValues: Set(echoedAliases.keys).union(own).map { chat in
            (chat, ownMentionAliases(name: tribes[chat]?.myAlias ?? name, echoed: echoedAliases[chat] ?? []))
        })
        plainMentionAliases = ownMentionAliases(name: name, echoed: [])
    }

    // MARK: Person colours (direction D)

    /// Yours, by your key everywhere, as the official apps key their own
    /// messages. Every other colour comes from `hue(pubkey:alias:inTribe:)`.
    public private(set) var myHue = PersonHue(pubkey: "", alias: nil, inTribe: false)
    /// The colours other devices gave people and chats, by colour key, as
    /// `#rrggbb` (`Engine.syncedColours`).
    public private(set) var syncedColours: [String: String] = [:]
    /// The file says Face ID is on on another device and it is off here:
    /// You offers to turn it on, with a face (`turnOnBiometrics`).
    public internal(set) var biometricsOffered = false
    /// The file holds an agent key that differs from the one connected
    /// here; the connect panel offers it (`adoptSyncedAgentKey`).
    public private(set) var agentKeyAvailable = false
    /// Whether the Authenticator screen is unlocked right now after a fresh
    /// biometric/passcode check (`AppModel+Authenticator`).
    public internal(set) var authenticatorUnlocked = false
    /// Live 2FA entries loaded in memory ONLY while `authenticatorUnlocked` is true.
    public internal(set) var authenticatorEntries: [AuthenticatorEntry] = []
    /// Latest observed clock drift (`deviceTime - serverTime`) in seconds, if known.
    public internal(set) var authenticatorClockSkew: TimeInterval?
    /// An `otpauth://totp/...` URI waiting for confirmation once Authenticator unlocks.
    public var pendingAuthenticatorURI: TOTPUri?
    /// Guard against overlapping biometric prompts while unlocking Authenticator.
    @ObservationIgnored var authenticatorAuthenticating = false
    /// 60-second idle auto-lock task for Authenticator.
    @ObservationIgnored var authenticatorIdleTask: Task<Void, Never>?
    /// Test seam replacing the system biometric/passcode check for Authenticator.
    @ObservationIgnored public var authenticatorGate: (@Sendable (String) async -> Bool)?

    /// Someone in a boost, a thread or a call: you, or who they said they
    /// are (a tribe member by alias, or the contact, whose key is the chat's).
    public func avatar(fromMe: Bool, alias: String?, photoURL: String?, chat: String, inTribe: Bool) -> Sender {
        fromMe ? me(in: chat) : Sender(alias: alias, photoURL: photoURL, hue: hue(pubkey: chat, alias: alias, inTribe: inTribe))
    }

    public func hue(of member: TribeMember) -> PersonHue {
        hue(pubkey: member.pubkey, alias: member.alias, inTribe: true)
    }

    /// Who a payment was with (`counterpart`, when anyone is known).
    public func hue(of payment: PaymentItem) -> PersonHue {
        hue(pubkey: payment.chat, alias: payment.counterpart, inTribe: payment.isTribe)
    }

    /// Someone known by their key: a contact, or a tribe member (by alias).
    /// The colour another device gave them (`syncedColours`) if it did, else the hash.
    public func hue(pubkey: String?, alias: String?, inTribe: Bool) -> PersonHue {
        if let pubkey, pubkey == myPubkey { return myHue }
        return PersonHue(pubkey: pubkey ?? "", alias: alias, inTribe: inTribe, synced: syncedColours)
    }

    /// What this account's preferences file gives the app beyond the
    /// settings it reads from `settings()`: the colours other devices gave
    /// (`chat_color`, import-only), what Face ID's choice elsewhere asks
    /// of this device, and whether the file holds a different agent key.
    /// Read when an account opens and on every `.preferencesChanged`.
    private func refreshSyncedPreferences(_ engine: Engine) async {
        let colours = (try? await engine.syncedColours()) ?? [:]
        let wish = try? await engine.biometricWish()
        let adoptable = await engine.agentCredentialAdoptable
        guard self.engine === engine else { return }
        if colours != syncedColours { syncedColours = colours }
        agentKeyAvailable = adoptable
        await refreshAuthenticatorIfUnlocked(engine)
        guard self.engine === engine else { return }
        guard let biometrics = profile?.biometrics, let wish else {
            biometricsOffered = false
            return
        }
        let on = await Task.detached { biometrics.isOn }.value
        guard self.engine === engine else { return }
        if wish {
            // Never turned on from the file: Face ID needs a face here.
            biometricsOffered = !on && BiometricUnlock.available != nil
        } else {
            biometricsOffered = false
            // Turning it off is the safe direction; and it writes nothing back.
            if on { _ = try? await Task.detached { try biometrics.turnOff() }.value }
        }
    }

    /// Takes the agent key the file holds in place of the one connected
    /// here, after the person confirmed (`agentKeyAvailable`). The running
    /// agent is handed it as a manual connect would be.
    public func adoptSyncedAgentKey() async throws {
        let engine = try signedIn()
        try await engine.adoptSyncedAgentCredential()
        agentKeyAvailable = await engine.agentCredentialAdoptable
    }

    /// What this device adds to the account's synced preferences: Face ID
    /// where the platform syncs it and the account has a PIN, the PIN timeout
    /// where the account has a PIN, the agent's
    /// credential where there is an agent.
    private func preferenceCapabilities(for profile: Profile?) -> PreferenceCapabilities {
        let agentCredential = agentHost == nil ? nil : profile.map { profile in
            AgentCredentialSync(item: profile.agentCredential) { [weak self] in
                Task { @MainActor in self?.agent?.reloadConnection() }
            }
        }
        return PreferenceCapabilities(
            biometrics: platform.syncsBiometrics && profile?.biometrics != nil,
            pinTimeout: profile?.requiresPIN == true,
            agentCredential: agentCredential,
            authenticator: profile?.authenticator
        )
    }

    public func signedIn() throws -> Engine {
        guard let engine else { throw PeelError("not signed in") }
        return engine
    }

    func open(_ profile: Profile, pin: String) async throws {
        // Loading derives keys and opens the database; keep it off the main thread.
        let engine = try await Task.detached { try await Account.load(profile, pin: pin) }.value
        await attach(engine)
    }

    /// Drops everything shown about the account that was open.
    private func resetAccountState() {
        accountTasks.forEach { $0.cancel() }
        accountTasks = []
        localApps.close()
        closeWallet()
        if let inbox = serverInbox {
            serverInbox = nil
            Task { await inbox.stopAll() }
        }
        boxes.inboxLinksChanged = nil
        boxes.close()
        boxes.sign = nil
        stadeumSignIn.close()
        stadeumSignIn.sign = nil
        stadeumSignIn.allowsLoopback = nil
        siteLocations = []
        sitePermissions = []
        agentHost?.close(in: self)
        proposals.close()
        platform.pasteboard.clearSecret()
        // Players are keyed by message id, which the next account reuses.
        platform.playback.closeFullScreen()
        platform.playback.stop()
        conversations = []
        agentContact = nil
        tribes = [:]
        linkedTribes = [:]
        knownMembers = [:]
        joinAnswers = [:]
        jamieApprovals.leaving = [:]
        jamieApprovals.saidOthers = []
        jamieMarkNotes = [:]
        invites = [:]
        pendingInvites = []
        focus = nil
        destination = nil
        chatsReturn = nil
        appsReturn = nil
        accountPage = .profile
        searchQuery = ""
        sidebarSearch.clear()
        timeline = .empty
        openThread = nil
        reader = nil
        pausedThread = nil
        detailsChat = nil
        threads = []
        replyTargets = [:]
        // Peel's own pasted or promised files: in a tray, or under a failed upload.
        (pendingFiles.values.joined() + attachmentHandles.values.compactMap(\.localFile))
            .forEach { IncomingFiles.discard($0) }
        pendingFiles = [:]
        cancelVideoJobs()
        attachmentPrices = [:]
        modelSight.removeAll()
        composerFocus = [:]
        dropTarget = nil
        viewer = nil
        attachmentHandles = [:]
        drafts = [:]
        chatRows = []
        threadRows = []
        readStates = [:]
        conversationNotices = [:]
        connectionNotices = ConnectionNotices()
        notice = nil
        serverCheckNotice = nil
        syncedNotice = nil
        caughtUpHere = false
        syncFailing = false
        connection = .offline(retryIn: nil)
        connectionError = nil
        reconnectAt = nil
        showingConnection = false
        restoreProgress = RestoreProgress()
        myAlias = nil
        myPhotoURL = nil
        myContactInfo = nil
        echoedAliases = [:]
        refreshMentionAliases()
        myServer = nil
        calls.reset()
        talk.hangUp()
        money.reset()
        balanceMsat = nil
        wordsConfirmed = true
        waitingMsat = 0
        paymentConfirmationMsat = Engine.defaultPaymentConfirmationMsat
        moneyInFlight = []
        boostAmountMsat = Engine.defaultBoostAmountMsat
        autoDownloadsMedia = true
        boostToConfirm = nil
        savedLayout = ChatSections.Layout()
        sidebarLayout = savedLayout
        senderZoneCache = [:]
        agentNameFollow.reset()
        syncedColours = [:]
        biometricsOffered = false
        agentKeyAvailable = false
        lockAuthenticator()
        authenticatorClockSkew = nil
        pendingAuthenticatorURI = nil
        lastActiveAt = nil
        leftForegroundAt = nil
        lockOffersBiometrics = false
        onboardingInviteOrigin = nil
        notifier.reset()
    }

    func attach(_ engine: Engine) async {
        // An error from before this account opened no longer applies.
        notice = nil
        serverCheckNotice = nil
        syncedNotice = nil
        self.engine = engine
        let storage = engine.storage
        let settings = await engine.settings()
        myAlias = settings.alias.nilIfEmpty
        myPhotoURL = settings.photoURL
        // Warm the cache so the You tab's icon has the photo at launch.
        if let photo = settings.photoURL?.httpsOnly.flatMap(URL.init) {
            Task { _ = await ImageCache.photos.image(photo: photo) }
        }
        myContactInfo = settings.contactInfo
        echoedAliases = settings.echoedAliases
        refreshMentionAliases()
        myServer = settings.server
        calls.attach(
            engine, server: settings.callServer,
            startSettings: settings.callStartSettings ?? [:]
        )
        boxes.sign = { try await engine.signBoxLink($0) }
        boxes.accountName = { [weak self] in self?.myAlias }
        stadeumSignIn.sign = { try await engine.signStadeumSignIn($0) }
        stadeumSignIn.accountName = { [weak self] in self?.myAlias }
        stadeumSignIn.allowsLoopback = { [weak self] in self?.profile?.kind == .development }
        if let profile { boxes.open(profile) }
        let inboxTransport = URLSessionServerInboxTransport()
        let fallbackEventStore = LiveServerEventStore(
            transport: inboxTransport,
            linksProvider: { [weak self] in
                await MainActor.run { self?.boxes.links ?? [] }
            }
        )
        let inboxWatcher = ServerInboxWatcher(
            store: serverEventStore,
            fallbackStore: fallbackEventStore,
            cursorStore: storage,
            transport: inboxTransport,
            ruleStore: serverAlertRuleStore,
            evaluator: serverAlertEvaluator,
            renewLink: { [weak self] url in
                try await self?.boxes.renewLink(at: url)
            },
            onEvent: { [weak self] result in
                await self?.deliverServerAlert(result)
            }
        )
        serverInbox = inboxWatcher
        boxes.inboxLinksChanged = { [weak self] links in
            guard let inbox = self?.serverInbox else { return }
            Task { await inbox.sync(links: links) }
        }
        let initialLinks = boxes.links
        Task {
            await inboxWatcher.sync(links: initialLinks)
            _ = await inboxWatcher.evaluatePendingEvents()
            _ = await inboxWatcher.archiveSilentEvents()
        }
        pinTimeoutHours = settings.pinTimeoutHours ?? UserDefaults.standard.object(forKey: "pinTimeoutHours") as? Int
            ?? PINTimeout.unsetDefault
        balanceMsat = settings.balanceMsat
        wordsConfirmed = settings.wordsConfirmed ?? false
        paymentConfirmationMsat = settings.paymentConfirmationMsat ?? Engine.defaultPaymentConfirmationMsat
        boostAmountMsat = settings.boostAmountMsat ?? Engine.defaultBoostAmountMsat
        autoDownloadsMedia = settings.autoDownloadsMedia ?? true
        savedLayout = Self.layout(settings)
        sidebarLayout = savedLayout
        // What an earlier build kept of Hive goes, unsaid: what the wallet granted its workspaces
        // (before the pairing that names them, so a failure is tried again next time), the pairing's
        // credential, and the apps pinned from them (docs/jamie-tribes.md says what is left in a tribe).
        if let profile {
            do {
                try await engine.forgetWalletConnections(ofWorkspaces: profile.legacyHiveWorkspaces())
                try profile.deleteLegacyHive()
            } catch {
                Diagnostics.note(error: error)
            }
        }
        try? await engine.forgetPinnedAppRecords()
        activeLease.isForeground = platform.presence.isFrontmost
        connection = settings.connection
        updateActiveLease()
        restoreProgress.restoring = settings.restoring
        // Forgotten while loading.
        guard self.engine === engine else { return }
        if let profile { agentHost?.open(profile, engine: engine, in: self) }
        // With no agent here (the phone), the agent's DM is still the agent
        // chat: the agent is this account's own, from the same words.
        if agentHost == nil, let agent = try? await engine.agentPubkey(), self.engine === engine { agentContact = agent }
        // The proposals' watch before the device requests, whose cards it keeps.
        await proposals.open(storage)
        proposals.isTribe = { [weak self] chat in self?.tribes[chat] != nil }
        if let handler = agentHost?.deviceRequests(for: engine) { await engine.answerDeviceRequests(with: handler) }
        await engine.configurePreferences(preferenceCapabilities(for: profile))
        await refreshSyncedPreferences(engine)
        guard self.engine === engine else { return }
        notifier.style = settings.notificationStyle ?? .default
        notifier.sound = settings.notificationSound ?? ""
        notifier.attach(storage, showsText: settings.notificationShowsText ?? false)
        // A notification clicked on the lock screen chose the chat before there was an engine.
        if selectedChat != nil { observeMessages() }
        let walletTasks = await openWallet(engine)
        accountTasks = walletTasks + [
            Task { await self.observeSiteLocations(storage) },
            Task { await self.observeSitePermissions(storage) },
            Task { await self.observeConversations(storage) },
            Task { await self.observeTribes(storage) },
            Task { await self.observeInvites(storage) },
            Task { await self.observeWaiting(storage) },
            Task { await self.observeReadStates(storage) },
            Task { await self.observeThreads(storage) },
            Task { await self.observeRecentCalls(storage) },
            Task { await self.consumeEvents(engine) },
        ]
        await engine.start()
    }

    /// The server check's banner goes on a new connection, on a recovery, and
    /// once caught up. Not on a live message: one can arrive while catching up
    /// keeps failing, and that banner is the only sign of it.
    private func clearServerCheckNotice() {
        if notice != nil, notice == serverCheckNotice { notice = nil }
        serverCheckNotice = nil
    }

    private func consumeEvents(_ engine: Engine) async {
        for await event in engine.events where !Task.isCancelled {
            switch event {
            case .connection(let state):
                connection = state
                if state == .connected {
                    caughtUpHere = false
                    connectionError = nil
                    clearServerCheckNotice()
                    // What failed to download while offline is tried again.
                    retryPendingMedia()
                    // Jamie knowing who is speaking in each tribe: the lists need the connection.
                    markLinkedJamies()
                    Task { await engine.refreshReadsAndMutes() }
                }
                if case .offline(let seconds?) = state {
                    reconnectAt = .now.addingTimeInterval(TimeInterval(seconds))
                } else {
                    reconnectAt = nil
                }
            case .conversationError(let chat, let message, let transient):
                Diagnostics.note(errorKind: .engine, detail: message)
                let shown = PeelError.problem(message)
                conversationNotices[chat] = shown
                connectionNotices.noted(message, shown: shown, in: chat, transient: transient)
            case .connectionError(let message):
                Diagnostics.note(errorKind: .connection, detail: message)
                connectionError = PeelError.problem(message)
            case .registered(let contactInfo):
                myContactInfo = contactInfo
                // Your key keys your colour.
                rebuildRows()
            case .balance(let msat):
                balanceMsat = msat
            case .coreError(let message):
                Diagnostics.note(errorKind: .core, detail: message)
                let shown = PeelError.problem(message)
                notice = shown
                if message.hasPrefix(Engine.connectionFailedNotice) {
                    syncedNotice = shown
                }
            case .coreRecovered:
                coreRecoveries += 1
            case .syncFailing(let failing):
                syncFailing = failing
            case .serverCheckRecovered:
                clearServerCheckNotice()
            case .serverCheckError(let message):
                Diagnostics.note(errorKind: .server, detail: message)
                notice = PeelError.problem(message)
                serverCheckNotice = notice
            case .history(let phase, let reached, let end):
                switch phase {
                case .contacts: restoreProgress.contacts = .init(reached: reached, end: end)
                case .messages: restoreProgress.messages = .init(reached: reached, end: end)
                }
                checkOwnMessageStatus()
            case .historyResumed(let restart):
                if restoreProgress.paused != nil { restoreProgress.outcome = nil }
                if restart { (restoreProgress.contacts, restoreProgress.messages) = (nil, nil) }
                caughtUpHere = false
            case .caughtUp:
                caughtUpHere = true
                syncFailing = false
                clearServerCheckNotice()
                if notice != nil, notice == syncedNotice { notice = nil }
                syncedNotice = nil
                dropStaleConnectionNotices()
                markEverythingReadIfClear()
            case .historyDone:
                restoreProgress.restoring = false
                restoreProgress.outcome = .finished
                notifier.historyEnded()
                // A safety net: a missed `.profile` must not leave the header stale.
                let settings = await engine.settings()
                myAlias = settings.alias.nilIfEmpty
                myPhotoURL = settings.photoURL
                rebuildRows()
            case .profile(let alias, let photoURL):
                myAlias = alias.nilIfEmpty
                myPhotoURL = photoURL
                refreshMentionAliases()
                rebuildRows()
            case .echoedAliases(let echoed):
                echoedAliases = echoed
                refreshMentionAliases()
            case .tribeMoved(let from, let to):
                tribeMoved(from: from, to: to)
            case .historyFailed(let reason):
                Diagnostics.note(errorKind: .engine, detail: "history failed: \(reason)")
                // Not the end of the first sync: what Resume brings in is not notified.
                restoreProgress.outcome = .failed(PeelError.problem(reason))
                caughtUpHere = false
            case .transfer(let id, let direction, let bytes, let total):
                attachment(id).transfer(bytes: bytes, total: total)
                if direction == .upload, id == trackedUpload { uploadProgressed(bytes: bytes, total: total) }
            case .message(let row, _) where row.deleted:
                // Its decrypted file is gone; nothing may still point at it.
                if let id = row.id { attachmentHandles[id] = nil }
            case .message(let message, let arrival):
                notifier.received(message, arrival)
                approveJamie(asking: message)
                if !message.fromMe { proposals.noticed(message) }
                // A received attachment downloads as it arrives (through the setting and limits), not when its tile first shows.
                if arrival == .live { autoDownloadReceived(message) }
            case .moneyReceived(let message):
                money.received(Receipt(message))
            case .invoicePaid(let invoice):
                money.received(Receipt(invoice))
            case .contactAdded(let message):
                notifier.contactAdded(message)
            case .preferencesChanged:
                // The time zones are read where they are shown.
                let settings = await engine.settings()
                guard self.engine === engine else { break }
                paymentConfirmationMsat = settings.paymentConfirmationMsat ?? Engine.defaultPaymentConfirmationMsat
                boostAmountMsat = settings.boostAmountMsat ?? Engine.defaultBoostAmountMsat
                autoDownloadsMedia = settings.autoDownloadsMedia ?? true
                let layout = Self.layout(settings, keeping: sidebarLayout)
                savedLayout = layout
                sidebarLayout = layout
                if let hours = settings.pinTimeoutHours, hours != pinTimeoutHours {
                    pinTimeoutHours = hours
                    profile?.rememberedPIN?.timeoutChanged(to: hours)
                }
                await refreshSyncedPreferences(engine)
            case .sendStatus:
                break
            }
        }
    }

    private func observeConversations(_ storage: Storage) async {
        do {
            for try await rows in storage.conversations() where !Task.isCancelled {
                // Rows carry the contact's name and photo, and whether it is a
                // tribe; not its preview, which every new message moves (the
                // timeline's own emission rebuilds for those).
                let open = { (rows: [Conversation]) in rows.first { $0.chat == self.selectedChat } }
                let (old, new) = (open(conversations), open(rows))
                let changed = old?.alias != new?.alias || old?.photoURL != new?.photoURL || old?.isTribe != new?.isTribe
                conversations = rows
                if changed { rebuildRows() }
                followAgentChat()
                followAgentAlias(rows)
                if destination == nil, platform.opensFirstChat, let first = rows.first {
                    destination = .chat(first.chat)
                }
            }
        } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load the chats", table: "Shared")) }
        }
    }

    private func observeReadStates(_ storage: Storage) async {
        do {
            for try await states in storage.readStates() where !Task.isCancelled {
                let previous = readStates
                readStates = states
                notifier.readStatesChanged(to: states, from: previous, unread: unreadCount)
                markSelectedChatRead()
            }
        } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load unread counts", table: "Shared")) }
        }
    }

    private func observeTribes(_ storage: Storage) async {
        do {
            for try await records in storage.tribesByPubkey() where !Task.isCancelled {
                let before = selectedChat.map(me(in:))
                let renamed = records.mapValues(\.myAlias) != tribes.mapValues(\.myAlias)
                tribes = records
                if renamed { refreshMentionAliases() }
                // Your own rows in the open tribe show how you appear there.
                if selectedChat.map(me(in:)) != before { rebuildRows() }
            }
        } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load tribes", table: "Shared")) }
        }
    }

    private func observeWaiting(_ storage: Storage) async {
        do {
            for try await msat in storage.waitingUpdates() where !Task.isCancelled {
                waitingMsat = msat
            }
        } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load waiting payments", table: "Shared")) }
        }
    }

    private func observeInvites(_ storage: Storage) async {
        do {
            for try await list in storage.invites() where !Task.isCancelled {
                invites = Dictionary(list.map { ($0.code, $0) }, uniquingKeysWith: { first, _ in first })
                pendingInvites = list.filter(\.isPending)
            }
        } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load invites", table: "Shared")) }
        }
    }

    /// Follows the open chat's messages and, for a tribe, its pinned message,
    /// which a pin, an edit or a delete can change.
    /// `keepingRows`: the same chat's window grew, so what is drawn stays
    /// until the longer one comes.
    private func observeMessages(keepingRows: Bool = false) {
        messagesTask?.cancel()
        if !keepingRows {
            pinTask?.cancel()
            timeline = .empty
            chatRows = []
            loadedChat = nil
            pinnedMessage = nil
        }
        guard let storage = engine?.storage, let chat = selectedChat else { return }
        let window = timelineWindow
        let limit = window?.limit ?? newestLimit
        TimelineLog.log("\(TimelineLog.tag(chat)) timeline reset, limit \(limit)")
        messagesTask = Task {
            do {
                for try await timeline in storage.timeline(
                    in: chat, from: window?.start, limit: limit
                ) where !Task.isCancelled {
                    TimelineLog.log("\(TimelineLog.tag(chat)) timeline loaded: \(timeline.messages.count) messages, "
                        + "\(timeline.threads.count) threads, limit \(limit)")
                    self.timeline = timeline
                    loadingOlder = false
                    rebuildChatRows()
                    if loadedChat != chat { loadedChat = chat }
                }
            } catch {
                guard !Task.isCancelled else { return }
                notice = PeelError.noted(error, couldNot: String(localized: "load this chat's messages", table: "Shared"))
                // Its list shows, empty, rather than nothing at all.
                if loadedChat != chat { loadedChat = chat }
            }
        }
        // The same chat's pin, still followed.
        guard !keepingRows else { return }
        pinTask = Task {
            do {
                for try await pinned in storage.pinnedMessage(in: chat) where !Task.isCancelled {
                    pinnedMessage = pinned
                }
            } catch {
                if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load the pinned message", table: "Shared")) }
            }
        }
    }

    /// Follows the thread open in the side panel.
    private func observeThread() {
        threadTask?.cancel()
        thread = nil
        threadRows = []
        guard let storage = engine?.storage, let open = openThread else { return }
        threadTask = Task {
            do {
                for try await thread in storage.thread(open.uuid, in: open.chat) where !Task.isCancelled {
                    self.thread = thread
                    rebuildThreadRows()
                }
            } catch {
                if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load the thread", table: "Shared")) }
            }
        }
    }

    private func observeRecentCalls(_ storage: Storage) async {
        do { try await calls.observeRecent(storage) } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load recent calls", table: "Shared")) }
        }
    }

    private func observeThreads(_ storage: Storage) async {
        do {
            for try await rows in storage.threads() where !Task.isCancelled {
                threads = rows
            }
        } catch {
            if !Task.isCancelled { notice = PeelError.noted(error, couldNot: String(localized: "load threads", table: "Shared")) }
        }
    }
}

/// What a tribe linked in a message is, as its card last read it
/// (`AppModel.loadLinkedTribe`).
public enum LinkedTribe: Equatable, Sendable {
    case loading
    case loaded(TribeInfo)
    /// Listed on a host other than the account's own: not read.
    case elsewhere
    case deleted
    case failed(String)

    public var info: TribeInfo? {
        if case .loaded(let info) = self { info } else { nil }
    }

    public var problem: String? {
        if case .failed(let problem) = self { problem } else { nil }
    }
}

/// Where a Connect panel was opened from, so it opens beside that button:
/// the chat's card, its DM's composer place, the Account page's provider
/// or key, or Automations.
public enum AgentConnectSource: Hashable, Sendable {
    case chat, dm, account, accountKey, automations
}

extension AppModel.Destination {
    var chat: String? {
        if case .chat(let chat) = self { chat } else { nil }
    }
}
