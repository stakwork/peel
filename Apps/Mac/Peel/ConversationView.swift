import SwiftUI
import PeelCore
import PeelUI

/// A chat: its header, the conversation and the composer, with the open
/// thread beside it. On a window too narrow for both, the thread covers the
/// conversation, which stays as it was under it.
struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    /// Dragged on its divider; remembered on this Mac (a convenience).
    @AppStorage("threadWidth") private var threadWidth: Double = ThreadPanel.width

    /// The narrowest the conversation (or the agent chat) gets beside a panel.
    static let minimumWidth: CGFloat = 380
    /// How narrow and how wide the thread (or a memory) may be dragged.
    static let threadRange = 300.0...560.0

    var body: some View {
        let thread = model.openThread.flatMap { $0.chat == conversation.chat ? $0 : nil }
        // The details of a chat take the thread's place; each closes the other.
        // A long message open in the reader covers either until it closes.
        let reader = model.reader.flatMap { $0.chat == conversation.chat ? $0 : nil }
        let side: ChatSide? = reader.map { ChatSide.reader($0) }
            ?? thread.map { ChatSide.thread($0) }
            ?? (model.detailsChat == conversation.chat ? .details : nil)
        SidePanelSplit(item: side, width: $threadWidth, range: Self.threadRange,
                       standard: ThreadPanel.width, minimumMain: Self.minimumWidth) {
            // Its draft lives in the model, so it survives being covered.
            ChatColumn(conversation: conversation)
        } panel: { side, beside in
            switch side {
            case .thread(let thread):
                ThreadPanel(conversation: conversation, ref: thread, beside: beside)
            case .details:
                ChatDetailsPanel(conversation: conversation)
            case .reader(let message):
                MessageReaderPanel(message: message)
            }
        }
        // The thread closed (its X, Escape): the keys go back to the chat's
        // composer, not left on the window. Not when the sidebar has them.
        .onChange(of: side == nil) { _, closed in
            if closed, !model.sidebarHasKeys { model.composerFocus[.chat(conversation.chat), default: 0] += 1 }
        }
    }
}

/// What the chat's side panel shows.
private enum ChatSide: Identifiable {
    case thread(ThreadRef)
    /// The contact's or the tribe's details.
    case details
    /// A long message whole (`AppModel.reader`).
    case reader(ReaderMessage)

    var id: String {
        switch self {
        case .thread(let ref): "thread-\(ref.uuid)"
        case .details: "details"
        case .reader(let message): "reader-\(message.id)"
        }
    }
}

/// A contact's or a tribe's details, in the chat's side panel.
private struct ChatDetailsPanel: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    var body: some View {
        if conversation.isTribe, let tribe = model.tribes[conversation.chat] {
            TribeDetailsPanel(conversation: conversation, tribe: tribe, done: close)
        } else {
            ChatInfoPanel(conversation: conversation, done: close)
        }
    }

    private func close() { model.detailsChat = nil }
}

/// A column with a panel beside it on the right (a thread, the web pane, a
/// memory), resizable on its divider. On a window too narrow for both, the
/// panel covers the column, which stays made under it: hidden, out of reach
/// of the pointer, VoiceOver and the keyboard, and shown again as it was
/// (its list where you left it) when the panel closes. Made again, a list
/// opened afresh and lost its place.
///
/// The panel slides in and out over the column, laid out each frame
/// (`TrailingSlide`) so its AppKit views move with it; it shows the item it
/// was opened for until it has slid out. The column changes width once,
/// unanimated: narrower once the panel has slid in, wider as it starts to
/// slide out. Animated, every row of a list in it wrapped again at each
/// width on the way, and the list moved under you.
struct SidePanelSplit<Main: View, Panel: View, Item: Identifiable>: View {
    /// What the panel shows; nil closes it.
    let item: Item?
    /// Dragged on the divider.
    @Binding var width: Double
    /// How narrow and how wide the panel may be dragged.
    let range: ClosedRange<Double>
    /// Where a double-click on the divider puts it.
    let standard: Double
    /// The narrowest the column gets beside the panel.
    let minimumMain: CGFloat
    @ViewBuilder let main: () -> Main
    /// Told whether it is beside the column, or in its place.
    @ViewBuilder let panel: (_ item: Item, _ beside: Bool) -> Panel

    /// The column has made room for the open panel: from the end of its
    /// slide in, so the column is never narrowed beside an empty strip.
    @State private var roomMade = false
    /// The panel is in, sliding or slid; its slide's end makes the room.
    @State private var panelShown = false
    /// Sliding out: still in, until its slide's end takes it out.
    @State private var leaving = false
    /// The item last shown, which the panel shows while it slides out.
    @State private var kept: Item?
    /// Each slide's number: only the latest one's end makes the room, or
    /// takes the panel out.
    @State private var slide = 0
    /// The panel's slide in, which the column's fade and its room follow.
    private static var slideIn: Double { 0.2 }

    private var isOpen: Bool { item != nil }

    var body: some View {
        // Always inside the reader and always made, so neither opening the
        // panel nor crossing the width that fits both makes the column again.
        GeometryReader { geometry in
            // Beside the column, the panel gets what is left up to the width
            // it was dragged to, so a drag or a narrow window shrinks it
            // before it has to cover the column.
            let room = Double(geometry.size.width - minimumMain - 1)
            let both = room >= range.lowerBound
            let covered = isOpen && !both
            HStack(spacing: 0) {
                main()
                    // Fading under the panel as it slides over.
                    .animation(.easeOut(duration: Self.slideIn)) { $0.opacity(covered ? 0 : 1) }
                    .allowsHitTesting(!covered)
                    .accessibilityHidden(covered)
                    .disabled(covered)
                    // What has the keyboard in it gives it up (`ComposerField`).
                    .environment(\.coveredByPanel, covered)
                if isOpen, both, roomMade {
                    // Where the divider and the panel slide in.
                    Color.clear.frame(width: min(width, room) + 1)
                }
            }
            // Whoever opened or closed the panel inside an animation, the
            // column's width changes at once.
            .transaction(value: isOpen) { $0.animation = nil }
            .overlay(alignment: .trailing) {
                ZStack {
                    if panelShown || leaving, let shown = item ?? kept {
                        TrailingSlide(shown: leaving ? 0 : 1) {
                            HStack(spacing: 0) {
                                if both {
                                    PaneDivider(width: $width, range: range.lowerBound...min(range.upperBound, room),
                                                standard: standard, growsTo: .leading)
                                }
                                panel(shown, both)
                                    .frame(width: both ? min(width, room) : nil)
                                    // A side panel's header is never where the page meets the rail.
                                    .environment(\.headerLeadingInset, 0)
                            }
                            .probedPanel()
                        }
                        // In by its transition; out by `leaving`, taken out
                        // only once slid out, so laid out the whole way.
                        .transition(AsymmetricTransition(insertion: PanelSlide(), removal: .identity))
                    }
                }
            }
        }
        .onAppear {
            panelShown = isOpen
            roomMade = isOpen
        }
        .onChange(of: item?.id, initial: true) {
            if let item { kept = item }
        }
        .onChange(of: isOpen) { _, open in
            slide += 1
            let number = slide
            guard open else {
                panelShown = false
                roomMade = false
                withAnimation(.easeIn(duration: 0.15)) {
                    leaving = true
                } completion: {
                    if slide == number {
                        leaving = false
                        kept = nil
                    }
                }
                return
            }
            // Opened again while sliding out: back in from where it is.
            withAnimation(.easeOut(duration: Self.slideIn)) {
                panelShown = true
                leaving = false
            } completion: {
                if slide == number { roomMade = true }
            }
        }
    }
}

/// A side panel's slide in from the trailing edge. Its place is moved by
/// layout (`TrailingSlide`), not by a drawn offset as `.move(edge:)` moves
/// it: the AppKit views in the panel (a list's table, the divider's handle)
/// are placed by its frame and ignore a drawn offset, so under `.move` the
/// thread's rows sat where the slide ends while its header and background
/// slid in around them. Not for the slide out: a removed view is no longer
/// laid out, so its AppKit views would stay put (`SidePanelSplit` keeps
/// the panel in until it has slid out).
private struct PanelSlide: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        TrailingSlide(shown: phase.isIdentity ? 1 : 0) { content }
    }
}

/// Lays its one view out at its own size, moved right by the part of its
/// width not `shown` (0 past the trailing edge, 1 in place). Animatable, so
/// a slide is a layout each frame that every view in it follows.
private struct TrailingSlide: Layout {
    var shown: Double

    var animatableData: Double {
        get { shown }
        set { shown = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(proposal) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX + bounds.width * (1 - shown), y: bounds.minY),
                              anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

extension EnvironmentValues {
    /// Under a panel that covers it (`SidePanelSplit`, a narrow window).
    @Entry var coveredByPanel = false
}

/// A chat's header, conversation and composer. Its own view, so resizing the
/// window or opening a thread does not redraw it.
private struct ChatColumn: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    var body: some View {
        let tribe = conversation.isTribe ? model.tribes[conversation.chat] : nil
        let composer = ComposerID.chat(conversation.chat)
        VStack(spacing: 0) {
            if conversation.isTribe {
                TribeHeader(conversation: conversation, tribe: tribe)
                if let tribe, let pinned = model.pinnedMessage, pinned.chat == conversation.chat {
                    PinnedMessageBar(message: pinned, tribe: tribe)
                }
            } else {
                // Its own per contact, so one's local time never shows under another.
                DirectHeader(conversation: conversation)
                    .id(conversation.chat)
            }
            if let search = model.search, search.chat == conversation.chat {
                ChatSearchBar(search: search, placeholder: String(localized: "Search in \(conversation.title)"))
            }
            // Made once per chat, with its messages: reusing one scroll view
            // across chats left the lazy stack blank at the bottom anchor
            // until it was scrolled, and one made empty while they loaded
            // and then again left late tasks moving its replacement.
            if model.loadedChat == conversation.chat {
                MessageList(rows: model.chatRows, composer: composer, canAnswer: tribe?.canManage == true)
                    .id(conversation.chat)
            } else {
                Spacer()
            }
            ChatFooter(
                conversation: conversation, tribe: tribe, composer: composer,
                placeholder: conversation.isTribe ? String(localized: "Message #\(conversation.name)") : String(localized: "Message \(conversation.name)"),
                paysTo: conversation.isTribe ? nil : conversation.name
            )
        }
        .fileDrop(into: composer)
        .videoTransferBar()
        .onAppear {
            // Opened from the sidebar's keys, the keys stay there.
            if !model.sidebarHasKeys { model.composerFocus[composer, default: 0] += 1 }
        }
    }
}

/// Under a chat or its thread: the chat's notice (a send refused, from
/// either composer), then the composer, or why the tribe takes no posts.
struct ChatFooter: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    let tribe: Tribe?
    let composer: ComposerID
    let placeholder: String
    var paysTo: String?
    /// The notice shows once: under the thread only when the thread has
    /// taken the chat's place.
    var showsNotice = true
    /// While the agent answers in its DM: send is Stop (`Composer.stop`).
    var stop: (@MainActor () -> Void)?

    var body: some View {
        if showsNotice, let notice = model.conversationNotices[conversation.chat] {
            Callout(detail: notice, icon: .problem, dismiss: { model.dismissNotice(in: conversation.chat) })
                .padding(.horizontal, Theme.Space.xl)
                .padding(.top, 6)
        }
        if let tribe, !tribe.canPost {
            TribeStatusBar(conversation: conversation, tribe: tribe)
        } else {
            Composer(
                composer: composer, placeholder: placeholder,
                loadMentionable: conversation.isTribe ? model.mentionLoader(conversation.chat) : nil,
                paysTo: paysTo, stop: stop
            )
            .id(composer)
        }
    }
}

/// A tribe's name, what it is about and what a message costs, then Call
/// and More (H1): Browser, the second brain and the app (tabs in the web pane), Members,
/// Tribe details (⌘I), the link, Notifications, Edit tribe for the owner and
/// Leave, confirmed in the menu. Members and Edit open below
/// More; Tribe details open in the side panel, from a click on the tribe's
/// name or icon too.
struct TribeHeader: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    let tribe: Tribe?

    @State private var panel: HeaderPanel?

    /// Which of the tribe's panels is open below More.
    private enum HeaderPanel: Equatable { case members, edit }

    private var subtitle: String? {
        guard let tribe else { return nil }
        return [
            tribe.isPrivate ? String(localized: "Private") : nil, tribe.summary?.trimmed.nilIfEmpty,
            String(localized: "\(tribe.messagePrice.text) a message"),
        ].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        DetailHeader(title: conversation.name, subtitle: subtitle, onTitle: { model.openDetails(of: conversation.chat) }) {
            ConversationIcon(conversation: conversation, size: Theme.AvatarSize.lg)
        } trailing: {
            HStack(spacing: Theme.Space.xs) {
                SearchHeaderButton(chat: conversation.chat)
                if tribe?.canPost != false {
                    CallHeaderButton(chat: conversation.chat)
                }
                HeaderMoreButton(chat: conversation.chat, detailsTitle: String(localized: "Tribe details"), entries: entries)
                .peelPopover(isPresented: shows(.members)) {
                    TribeMembersPanel(conversation: conversation, tribe: tribe) { panel = nil }
                }
                .peelPopover(isPresented: shows(.edit)) {
                    if let tribe { TribeSettingsForm(editing: tribe) { panel = nil } }
                }
            }
        }
        // A panel asked for in one tribe never opens over the next.
        .onChange(of: conversation.chat) { panel = nil }
    }

    private func entries(details: MenuEntry) -> [MenuEntry] {
        var edit: [MenuEntry] = []
        if let tribe, tribe.canManage {
            edit.append(.button("Edit tribe…", systemImage: "slider.horizontal.3") { panel = .edit })
        }
        return .sections(
            WebMenuEntries.entries(for: tribe, pane: model.web),
            [.button("Search", systemImage: "magnifyingglass", shortcut: .command("f")) {
                model.openSearch(in: conversation.chat)
             },
             .button("Members", systemImage: "person.2") { panel = .members },
             details]
                + (tribe.map(ConversationMenu.link) ?? [])
                + [ConversationMenu.notifications(for: conversation, model: model)],
            edit + (tribe.map { ConversationMenu.leave(conversation, $0, model: model) } ?? [])
        )
    }

    private func shows(_ which: HeaderPanel) -> Binding<Bool> {
        Binding { panel == which } set: { shown in
            if shown { panel = which } else if panel == which { panel = nil }
        }
    }
}

/// A chat header's More (•••): its menu below it, and the chat's details,
/// which open in the side panel however they are asked for: the menu's
/// Details (handed to `entries` to place), ⌘I from anywhere in the chat, or
/// a click on the header's name or icon.
struct HeaderMoreButton: View {
    @Environment(AppModel.self) private var model
    let chat: String
    /// "Details" for a contact, "Tribe details" for a tribe.
    var detailsTitle = String(localized: "Details")
    /// The menu, given its Details entry.
    let entries: @MainActor (_ details: MenuEntry) -> [MenuEntry]

    var body: some View {
        MenuButton(systemImage: "ellipsis", help: "More", source: "more-\(chat)") {
            entries(.button(detailsTitle, systemImage: "info.circle", shortcut: .command("i")) { model.openDetails(of: chat) })
        }
        .hiddenShortcut(KeyboardShortcut("i", modifiers: .command)) { model.openDetails(of: chat) }
    }
}

/// Who is in the tribe, its link, and leaving it. Only the owner gets the
/// full list from the tribes server; everyone else sees who has posted.
struct TribeMembersPanel: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    let tribe: Tribe?
    let done: () -> Void

    @State private var members: TribeMembers?
    @State private var problem: String?

    var body: some View {
        Panel(members?.complete == false ? String(localized: "Seen in #\(conversation.name)") : String(localized: "Members"), compact: true, close: done) {
            memberList
        } actions: {
            if let link = tribe?.link {
                CopyButton("Copy link", text: link, systemImage: "link", iconOnly: true)
            }
        } footer: {
            let exit = tribe?.exit
            if exit != nil || problem != nil {
                FormFooter(problem: problem) {
                    if let exit {
                        InlineConfirm(trigger: exit.title, confirm: exit.confirm(conversation.name)) {
                            await model.leave(conversation.chat)
                            done()
                        }
                    }
                }
            }
        }
        .task(id: conversation.chat) { await load() }
    }

    @ViewBuilder private var memberList: some View {
        if let members {
            let pending = members.members.filter(\.pending)
            let confirmed = members.members.filter { !$0.pending }
            let me = model.myPubkey
            let canManage = tribe?.canManage == true
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Requests to join a private tribe come first, as in the Mac app.
                    if !pending.isEmpty {
                        SectionHeader("Waiting for approval")
                            .padding(.horizontal, Theme.Space.sm)
                            .padding(.bottom, Theme.Space.xs)
                        ForEach(pending) { member in
                            MemberRow(alias: member.alias, photoURL: member.photoURL, hue: model.hue(of: member), note: nil) {
                                JoinRequestButtons { approve in await answer(member, approve: approve) }
                                    .fixedSize()
                            }
                            .peelMenu {
                                .sections(
                                    [
                                        .button("Approve", systemImage: "checkmark") {
                                            Task { await answer(member, approve: true) }
                                        },
                                        .button("Decline", systemImage: "xmark") {
                                            Task { await answer(member, approve: false) }
                                        },
                                    ],
                                    [.copy("Copy name", text: member.alias)]
                                )
                            }
                        }
                        SectionHeader("Members")
                            .padding(.horizontal, Theme.Space.sm)
                            .padding(.top, Theme.Space.xs)
                            .padding(.bottom, Theme.Space.xs)
                    }
                    // The server's list includes this account; the seen list does not.
                    if !members.complete {
                        let me = model.me(in: conversation.chat)
                        MemberRow(alias: me.name, photoURL: me.photoURL, hue: me.hue, note: String(localized: "you"))
                    }
                    ForEach(confirmed) { member in
                        let isMe = member.pubkey != nil && member.pubkey == me
                        MemberRow(alias: member.alias, photoURL: member.photoURL, hue: model.hue(of: member),
                                  note: isMe ? String(localized: "you, owner") : nil) {
                            if let pubkey = member.pubkey, !isMe, canManage {
                                InlineConfirm(trigger: "Remove", confirm: String(localized: "Remove \(member.alias)"), style: .text) {
                                    await kick(pubkey)
                                }
                                .font(Theme.font(12, .medium))
                                .foregroundStyle(Theme.secondaryText)
                            }
                        }
                        .peelMenu {
                            var remove: [MenuEntry] = []
                            if let pubkey = member.pubkey, !isMe, canManage {
                                remove.append(.destructive("Remove from tribe", systemImage: "person.badge.minus",
                                                           confirm: String(localized: "Remove \(member.alias)")) { Task { await kick(pubkey) } })
                            }
                            return .sections(
                                [.copy("Copy name", text: member.alias)], remove
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // The rows' own inset lines their text up with the panel's.
            .padding(.horizontal, -8)
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
        } else if problem == nil {
            TribeServerProgress()
        }
    }

    private func load() async {
        do {
            members = try await model.tribeMembers(conversation.chat)
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "load the members"))
        }
    }

    private func answer(_ member: TribeMember, approve: Bool) async -> Bool {
        guard let pubkey = member.pubkey else { return false }
        problem = nil
        do {
            try await model.answerJoinRequest(
                in: conversation.chat, .member(pubkey: pubkey, alias: member.alias), approve: approve
            )
        } catch {
            problem = PeelError.problem(error, couldNot: approve ? "approve" : "decline")
            return false
        }
        await load()
        return true
    }

    private func kick(_ pubkey: String) async {
        problem = nil
        do {
            try await model.kick(pubkey, from: conversation.chat)
            await load()
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "remove the member"))
        }
    }
}

private struct MemberRow<Actions: View>: View {
    let alias: String
    let photoURL: String?
    let hue: PersonHue
    let note: String?
    @ViewBuilder var actions: Actions

    var body: some View {
        ListRow {
            Avatar(name: alias, url: photoURL, size: Theme.AvatarSize.md, hue: hue)
        } title: {
            HStack(spacing: Theme.Space.sm) {
                Text(alias)
                    .foregroundStyle(hue.name)
                    .lineLimit(1)
                if let note {
                    Text(note)
                        .muted()
                }
            }
        } trailing: {
            actions
        }
    }
}

extension MemberRow where Actions == EmptyView {
    init(alias: String, photoURL: String?, hue: PersonHue, note: String?) {
        self.init(alias: alias, photoURL: photoURL, hue: hue, note: note) { EmptyView() }
    }
}

/// A quiet line between the messages: in a tribe "Name joined", "Name
/// left" and the owner's decisions, worded as the Mac app words them; in a
/// direct message a control message's readable text (`Message.controlLine(by:)`).
struct NoteLine: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.font(12))
            .foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
    }
}

struct DayDivider: View {
    let date: Date

    var body: some View {
        TitledDivider(title: Formatting.dayHeading(date))
    }
}

/// A rule across a list with its title in the middle: a day, or the agent
/// chat's "Old assistant chats (this Mac only)".
struct TitledDivider: View {
    let title: String

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Theme.divider.frame(height: 1)
            Badge(title, .outline)
            Theme.divider.frame(height: 1)
        }
        .padding(.vertical, Theme.Space.sm)
    }
}

/// "New messages" above the first message that was unread when the chat
/// opened; blue, because blue is unread.
struct NewMessagesDivider: View {
    var body: some View {
        HStack(spacing: 10) {
            Theme.accent.frame(height: 1)
            Text("New messages")
                .font(Theme.font(12, .semibold))
                .foregroundStyle(Theme.accent)
                .fixedSize()
        }
        .padding(.vertical, 6)
    }
}

/// "Not delivered" (or "Not uploaded", or for a payment or boost "Not
/// sent") with Retry and Discard. Discard asks once, in place. A payment's
/// Retry goes through `PaymentAttempt`: over the threshold it first asks
/// an orange "Send 1,000 sats" (or "Boost …") to click again.
struct UndeliveredActions: View {
    @Environment(AppModel.self) private var model
    let message: Message

    @State private var confirmingDiscard = false
    @State private var attempt = PaymentAttempt()

    private var isPayment: Bool { MessageType.payments.contains(message.type) }
    private var discardPrompt: String {
        message.type == MessageType.boost ? String(localized: "Discard this boost?")
            : message.type == MessageType.directPayment ? String(localized: "Discard this payment?")
            : message.type == MessageType.invoice ? String(localized: "Discard this request?") : String(localized: "Discard this message?")
    }

    var body: some View {
        HStack(spacing: 10) {
            if let armed = attempt.armed {
                Button { Task { await retry() } } label: {
                    Text(message.type == MessageType.boost ? String(localized: "Boost \(Sats.format(msat: armed))") : String(localized: "Send \(Sats.format(msat: armed))"))
                        .buttonProgress(attempt.working, size: .mini)
                }
                .monospacedDigit()
                .foregroundStyle(Theme.attention)
                .disabled(attempt.working)
                ConfirmHint()
                Button("Cancel") { attempt.armed = nil }
                    .foregroundStyle(Theme.secondaryText)
            } else {
                if !confirmingDiscard {
                    Text(message.undeliveredLabel)
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondaryText)
                    // Ours from history or another device is never paid again from here.
                    if message.isRetryable() {
                        Button { Task { await retry() } } label: { Text("Retry").buttonProgress(attempt.working, size: .mini) }
                            .foregroundStyle(Theme.accent)
                            .disabled(attempt.working)
                    }
                }
                if message.isDiscardable {
                    InlineConfirm(
                        trigger: "Discard", prompt: discardPrompt, confirm: "Discard", style: .text,
                        confirming: $confirmingDiscard
                    ) {
                        await model.discard(message)
                    }
                    .foregroundStyle(Theme.secondaryText)
                }
            }
            if let problem = attempt.problem {
                ProblemText(problem)
            }
        }
        .buttonStyle(.plain)
        .font(Theme.font(11, .medium))
    }

    private func retry() async {
        guard isPayment else { return await model.resend(message) }
        _ = await attempt.run { await model.retryPayment(message, confirmedMsat: $0) }
    }
}
