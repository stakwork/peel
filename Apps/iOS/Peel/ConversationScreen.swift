import PeelCore
import PeelUI
import SwiftUI

/// A chat (docs/design/iphone.md, screen 2): the header (back, the name
/// and its second line, Call and More sharing one glass capsule), the
/// model's rows (`AppModel.chatRows`) as flat rows, and the composer
/// floating at the bottom, riding the keyboard. A thread opens over it as
/// a sheet (`PhoneRouter.thread`). The tab bar is hidden here (`ChatsTab`).
struct ConversationScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    let chat: String
    /// The agent's DM (`AppModel.agentChat`): AGENT in the header, "Ask
    /// Peel", no bolt or call. Its cards stay on the Mac (decision 9).
    private var isAgent: Bool { model.agentChat == chat }

    /// A contact's local time, when they shared one and it is not yours.
    @State private var localTime: LocalTime?
    /// A call waiting for "Leave and start", while on another.
    @State private var pendingCall: PendingCall?
    /// Voice mode, the agent chat's (docs/voice-mode.md); idle in any other.
    @State private var voice = VoiceModeController()
    @AppStorage(VoiceDefaults.wakeListenKey) private var wakeListen = VoiceDefaults.wakeListen
    @Environment(\.scenePhase) private var scenePhase

    private var conversation: Conversation? {
        model.conversations.first { $0.chat == chat }
    }

    /// The rows last shown while the chat was open: the model clears its
    /// rows as the chat is left (Back, another tab) and while a window
    /// reloads, and the list keeps showing these through the pop and the
    /// reload rather than going blank. Not observed.
    @State private var held = HeldRows()
    /// The list is made once, as the chat's messages first load; where it
    /// opens is its controller's.
    @State private var opened = false

    var body: some View {
        let live = isLive
        let tribe = model.tribes[chat]
        let rows = live ? model.chatRows : held.rows
        let showsUnavailable = opened && rows.isEmpty && tribe?.canPost == false
        Group {
            if let tribe, showsUnavailable {
                TribeUnavailableView(tribe: tribe, conversation: conversation)
            } else if opened {
                // Made once per chat, with its messages, so it opens placed
                // among them; kept, with its place, while the chat is away.
                MessageList(rows: rows, composer: .chat(chat), live: live)
                    .id(chat)
            } else {
                Color.clear
            }
        }
        .onChange(of: live, initial: true) { _, live in
            if live, !opened { opened = true }
        }
        .onChange(of: model.chatRows, initial: true) { _, rows in
            if isLive { held.rows = rows }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if let search = model.search, search.chat == chat {
                    PhoneChatSearchBar(search: search, placeholder: String(localized: "Search in \(conversation?.title ?? String(localized: "chat"))"))
                }
                if let liveSession = LiveLocationManager.shared.session(in: chat) {
                    LiveLocationActiveBanner(session: liveSession) {
                        LiveLocationManager.shared.stop(chat: chat)
                    }
                }
                if let tribe, !showsUnavailable, let pinned = model.pinnedMessage, pinned.chat == chat {
                    PhonePinnedMessageBar(message: pinned, tribe: tribe)
                }
            }
        }
        .floatingBar(.bottom) { footer(tribe: tribe, showsUnavailable: showsUnavailable) }
        .videoTransferBar()
        .onCallBannerInset()
        .onAppear { attachVoice() }
        // "Hey Peel" listens only while this chat is on screen and in front.
        .onChange(of: wakeListen && isAgent && scenePhase == .active, initial: true) { _, on in
            if on { attachVoice(); voice.arm() } else { voice.disarm() }
        }
        .onDisappear {
            voice.disarm()
            voice.stop()
        }
        .navigationBarTitleDisplayMode(.inline)
        // Landscape is allowed only while a chat is on screen.
        .onAppear {
            OrientationLock.shared.chatVisible = true
            OrientationLock.shared.update()
        }
        .onDisappear {
            OrientationLock.shared.chatVisible = false
            OrientationLock.shared.update()
        }
        .toolbar { header(tribe: tribe) }
        // The boxes whose Jamie can join a call now, for the call menu.
        .task(id: chat) { await model.readCallBoxes() }
        .callSwitchConfirmation($pendingCall, model: model, router: router)
        .sheet(item: threadHere, onDismiss: router.threadDismissed) { thread in
            ThreadSheet(thread: thread, conversation: conversation)
        }
    }

    /// This chat's search is open: it takes the composer's place until closed.
    private var searching: Bool { model.search?.chat == chat }

    /// The model's rows are this chat's, loaded.
    private var isLive: Bool {
        model.selectedChat == chat && model.loadedChat == chat
    }

    final class HeldRows {
        var rows: [ChatRow] = []
    }

    /// The thread sheet's item: the router's, for this chat only.
    private var threadHere: Binding<ThreadRef?> {
        Binding { router.thread.wrappedValue.flatMap { $0.chat == chat ? $0 : nil } } set: { router.thread.wrappedValue = $0 }
    }

    // MARK: Header

    @ToolbarContentBuilder private func header(tribe: Tribe?) -> some ToolbarContent {
        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    Text(conversation?.name ?? "")
                        .phoneFont(PhoneFont.row.weight(.bold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if isAgent { AgentTag() }
                }
                TimelineView(.everyMinute) { context in
                    if let subtitle = subtitle(at: context.date) {
                        Text(subtitle)
                            .phoneFont(.time)
                            .monospacedDigit()
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { router.openDetails(chat) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits([.isHeader, .isButton])
            .accessibilityHint(detailsHint)
            .accessibilityAction(named: Text(detailsHint)) { router.openDetails(chat) }
            .task(id: chat) {
                if conversation?.isTribe == true {
                    await model.loadKnownMembers(chat)
                } else if !isAgent {
                    localTime = await model.localTime(of: chat, member: nil)
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if !isAgent, tribe?.canPost != false {
                // An account with no call server has no calls to start, as on the Mac.
                if model.calls.server != nil {
                    Menu("Call", systemImage: "phone") {
                        Button("Audio call", systemImage: "phone") {
                            PendingCall.start(chat: chat, audioOnly: true).ask(model, router, pending: $pendingCall)
                        }
                        Button("Video call", systemImage: "video") {
                            PendingCall.start(chat: chat, audioOnly: false).ask(model, router, pending: $pendingCall)
                        }
                        jamiePicker
                    }
                    .disabled(model.calls.startingIn != nil || model.calls.joiningRoom != nil)
                }
            }
            Menu("More", systemImage: "ellipsis") { moreMenu(tribe: tribe) }
        }
    }

    /// Who a call here brings Jamie from: a box Peel is linked to (whose
    /// call is encrypted, and may record on the canvas), or none
    /// (docs/jamie-calls.md).
    @ViewBuilder private var jamiePicker: some View {
        let jamies = model.callJamies(in: chat)
        if !jamies.isEmpty {
            Picker("Jamie", selection: Binding(
                get: { model.callJamie(in: chat)?.id ?? "" },
                set: { id in model.calls.pickJamie(JamieSource(id: id), in: chat) }
            )) {
                ForEach(jamies) { Text(model.name(of: $0)).tag($0.id) }
                Text("No Jamie").tag("")
            }
            .pickerStyle(.inline)
            if model.offersRecording(in: chat) {
                Toggle("Record on the canvas", isOn: Binding(
                    get: { model.calls.recordsOnCanvas(in: chat) },
                    set: { model.calls.setRecordsOnCanvas($0, in: chat) }
                ))
            }
        }
    }

    /// What tapping the header opens, by the chat's kind.
    private var detailsHint: String {
        conversation?.isTribe == true ? String(localized: "Tribe details") : String(localized: "Contact details")
    }

    /// A tribe's member count as its details count it; a person's local time.
    private func subtitle(at now: Date) -> String? {
        if conversation?.isTribe == true {
            if model.tribes[chat]?.canPost == false { return nil }
            return model.knownMembers[chat]?.countLabel
        }
        return model.localTimeLine(localTime, at: now)
    }

    @ViewBuilder private func moreMenu(tribe: Tribe?) -> some View {
        Button("Search", systemImage: "magnifyingglass") { model.openSearch(in: chat) }
        if let pinned = model.pinnedMessage, pinned.chat == chat {
            Button("Pinned message", systemImage: "pin") { router.open(pinned) }
        }
        if let link = tribe?.link {
            Button("Copy tribe link", systemImage: "link") {
                Clipboard.copy(link)
                CopyFeedback.announce()
            }
        }
        Button(detailsHint, systemImage: conversation?.isTribe == true ? "person.2" : "person.crop.circle") {
            router.openDetails(chat)
        }
    }

    // MARK: Voice mode

    /// What the phone gives voice mode. Cards stay on the Mac (decision 9),
    /// so stopping the agent's turn is the Mac's too: no `stopAgentTurn`.
    private func attachVoice() {
        guard isAgent else { return }
        voice.attach(model, hooks: .init(
            isAnswering: { model.agentUnanswered != nil },
            isWaitingApproval: { model.agentChat.map { model.waitingCards[$0] != nil } == true },
            stopAgentTurn: nil,
            blocked: { nil }
        ))
    }

    // MARK: Footer

    @ViewBuilder private func footer(tribe: Tribe?, showsUnavailable: Bool) -> some View {
        VStack(spacing: Theme.Space.sm) {
            if let notice = model.conversationNotices[chat] {
                NoticeBar(text: notice) { model.dismissNotice(in: chat) }
            }
            if let tribe, !tribe.canPost {
                if !showsUnavailable {
                    Text(tribe.unavailableDetail)
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                        .frame(maxWidth: .infinity)
                        .padding(Theme.Space.md)
                }
            } else if isAgent, voice.phase.isActive {
                VoicePanel(voice: voice)
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.bottom, Theme.Space.sm)
            } else if let conversation, !searching {
                PhoneComposer(
                    composer: .chat(chat),
                    placeholder: isAgent ? String(localized: "Ask Peel") : String(localized: "Message \(conversation.title)"),
                    loadMentionable: conversation.isTribe ? model.mentionLoader(chat) : nil,
                    paysTo: conversation.isTribe || isAgent ? nil : conversation.name
                ) {
                    // Voice mode, inside the bar. Its phrases (the "?") are
                    // in the panel that takes the bar's place once it is on.
                    if isAgent {
                        VoiceModeButton(voice: voice)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
        }
    }
}

/// The message the owner pinned, under the tribe's header (matching the Mac's
/// `PinnedMessageBar`): tapping jumps to the message, and the owner can unpin.
private struct PhonePinnedMessageBar: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    let message: Message
    let tribe: Tribe

    var body: some View {
        let sender = model.sender(of: message).label
        let preview = message.preview
        HStack(spacing: Theme.Space.sm) {
            Button { router.open(message) } label: {
                HStack(spacing: Theme.Space.sm) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.secondaryText)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(sender)
                            .phoneFont(PhoneFont.time.weight(.semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        Text(preview)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(String(localized: "Pinned message from \(sender): \(preview)"))
            .accessibilityHint(String(localized: "Jumps to the pinned message"))
            if tribe.canPin {
                Button("Unpin") { Task { await model.pin(nil, in: tribe.pubkey) } }
                    .buttonStyle(.plain)
                    .phoneFont(PhoneFont.secondary.weight(.medium))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel(String(localized: "Unpin from top of tribe"))
            }
        }
        .padding(.horizontal, Theme.phoneGutter)
        .padding(.vertical, 2)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Theme.divider.frame(height: 1) }
        .contextMenu {
            if let text = message.shownText.nilIfEmpty {
                Button("Copy", systemImage: "doc.on.doc") {
                    Clipboard.copy(text)
                    CopyFeedback.announce()
                }
            }
            if tribe.canPin {
                Button("Unpin from top of tribe", systemImage: "pin.slash") {
                    Task { await model.pin(nil, in: tribe.pubkey) }
                }
            }
        }
    }
}

/// The chat's notice (a send refused, a call that could not start), over
/// the composer, dismissed with its ✕.
struct NoticeBar: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(Theme.attention)
                .accessibilityHidden(true)
            Text(text)
                .phoneFont(.secondary)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, Theme.Space.md)
        .padding(.vertical, 4)
        .background(Theme.menu, in: RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous).strokeBorder(Theme.attention.opacity(0.28)))
        .padding(.horizontal, Theme.Space.md)
        .accessibilityElement(children: .combine)
    }
}

/// Shown in place of an empty message list when this account cannot post in a
/// tribe (waiting for approval, declined, removed, or deleted).
private struct TribeUnavailableView: View {
    @Environment(AppModel.self) private var model
    let tribe: Tribe
    let conversation: Conversation?

    private var title: String {
        switch tribe.status {
        case .pending: String(localized: "Waiting for approval")
        case .rejected: String(localized: "Request declined")
        case .removed: String(localized: "You were removed")
        case .deleted: String(localized: "Tribe deleted")
        case .active: String(localized: "You can't post in this tribe.")
        }
    }

    private var triggerTitle: String {
        tribe.status == .pending
            ? String(localized: "Cancel request")
            : (tribe.exit?.title ?? String(localized: "Remove from Peel", table: "Shared"))
    }

    var body: some View {
        VStack(spacing: Theme.Space.md) {
            TribeIcon(name: tribe.displayName, url: tribe.photoURL, pubkey: tribe.pubkey, size: 56)
                .opacity(tribe.status == .pending ? 1 : 0.6)
                .padding(.bottom, Theme.Space.xs)
                .accessibilityHidden(true)
            HStack(spacing: Theme.Space.sm) {
                if tribe.status == .pending {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .phoneFont(.headline)
                    .foregroundStyle(Theme.text)
            }
            Text(tribe.unavailableDetail)
                .phoneFont(.reply)
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let exit = tribe.exit {
                ConfirmInPlace(
                    trigger: triggerTitle,
                    confirm: exit.confirm(conversation?.name ?? tribe.displayName)
                ) {
                    await model.leave(tribe.pubkey)
                }
                .frame(maxWidth: 260)
                .padding(.top, Theme.Space.sm)
            }
        }
        .frame(maxWidth: 280)
        .padding(.horizontal, Theme.phoneGutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension Tribe {
    /// One-line explanation of why this account cannot post, by status.
    var unavailableDetail: String {
        switch status {
        case .pending: String(localized: "The owner has to approve your request.")
        case .rejected: String(localized: "The owner declined your request.")
        case .removed: String(localized: "The owner removed you.")
        case .deleted: String(localized: "The owner deleted this tribe.")
        case .active: String(localized: "You are not in this tribe.")
        }
    }
}

