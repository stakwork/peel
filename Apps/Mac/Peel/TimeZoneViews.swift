import SwiftUI
import PeelCore
import PeelUI

// Time zones in the app (`docs/design/README.md`, "Time zones", boards T1,
// T2, T3a and T6; Account's group, T4, is in `AccountView`). Shown quietly:
// their local time once per run, in the DM header, on hover; never a second
// timestamp on every message, and nothing at all when it is not known.

// MARK: - The run header's local time (T3a)

/// "· 14:05 local" after a run's time, in tertiary grey: the sender's time
/// when they wrote, only when their offset was not yours. The words and the
/// offset are in the tooltip and the accessibility label.
struct RunLocalTime: View {
    let date: Date
    let zone: TimeZone
    let name: String

    var body: some View {
        let time = Formatting.time(date, in: zone)
        Text("· \(time) local")
            .font(Theme.font(12))
            .monospacedDigit()
            .foregroundStyle(Theme.tertiaryText)
            .lineLimit(1)
            .fixedSize()
            .help("\(time) local time for \(name) · \(TimeZoneOffset.format(zone, at: date))")
            .accessibilityLabel("\(time) local time for \(name)")
    }
}

// MARK: - The hover card (T2)

/// Who a hover card is about: a contact (the chat's key) or a tribe member.
struct PersonRef: Hashable {
    let chat: String
    /// A tribe member's alias; nil for a contact.
    let alias: String?
    let name: String
    let photoURL: String?
    let hue: PersonHue

    /// From a row: someone else's message, in a DM or by a named member.
    init?(_ row: ChatRow) {
        guard !row.message.fromMe, !row.inTribe || row.member != nil else { return nil }
        alias = row.member
        chat = row.message.chat
        name = row.sender.name
        photoURL = row.sender.photoURL
        hue = row.sender.hue
    }
}

extension View {
    /// The person's hover card over this view, when there is someone to show.
    @ViewBuilder func personCard(_ person: PersonRef?) -> some View {
        if let person {
            peelHoverCard(person) { PersonCard(person: person) }
        } else {
            self
        }
    }
}

/// Photo, name (and a contact's short key), then their local time and how
/// far ahead or behind. No time line when they have not shared one.
struct PersonCard: View {
    @Environment(AppModel.self) private var model
    let person: PersonRef

    @State private var local: LocalTime?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.md) {
                Avatar(name: person.name, url: person.photoURL, size: Theme.AvatarSize.xl, hue: person.hue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name)
                        .font(Theme.font(15, .bold))
                        .lineLimit(1)
                    if person.alias == nil {
                        Text(Formatting.shortKey(person.chat))
                            .font(Theme.code(12))
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
            .padding(14)
            if let local {
                Theme.divider.frame(height: 1).padding(.horizontal, 14)
                TimelineView(.everyMinute) { context in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "clock")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondaryText)
                            .accessibilityHidden(true)
                        let time = Text(Formatting.time(context.date, in: local.zone)).bold()
                        let offset = Formatting.offset(model.difference(local.zone, at: context.date))
                        Text("\(time) local time · \(offset ?? String(localized: "same as yours"))")
                            .font(Theme.font(13))
                            .monospacedDigit()
                    }
                    .padding(14)
                }
            }
        }
        .frame(width: 280, alignment: .leading)
        .task { local = await model.localTime(of: person.chat, member: person.alias) }
    }
}

// MARK: - The DM header (T1)

/// A direct message's header: under the name, "02:14 local time · 6 h
/// ahead" while their offset is not yours, moving on with the minute; and
/// the chat's details, in the side panel from More, or a click on the name or icon.
struct DirectHeader: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    @State private var local: LocalTime?

    var body: some View {
        TimelineView(.everyMinute) { context in
            DetailHeader(
                title: conversation.name, subtitle: model.localTimeLine(local, at: context.date),
                onTitle: { model.openDetails(of: conversation.chat) }
            ) {
                ConversationIcon(conversation: conversation, size: Theme.AvatarSize.lg)
            } trailing: {
                HStack(spacing: Theme.Space.xs) {
                    SearchHeaderButton(chat: conversation.chat)
                    CallHeaderButton(chat: conversation.chat)
                    HeaderMoreButton(chat: conversation.chat) { details in
                        .sections(
                            WebMenuEntries.entries(for: nil, pane: model.web),
                            [.button("Search", systemImage: "magnifyingglass", shortcut: .command("f")) {
                                model.openSearch(in: conversation.chat)
                            },
                             details, ConversationMenu.notifications(for: conversation, model: model)],
                            ConversationMenu.delete(conversation, model: model)
                        )
                    }
                }
            }
        }
        // Asked again when a message of theirs brings an offset.
        .task(id: model.timeline.messages.last { !$0.fromMe && $0.senderTZ != nil }?.id) {
            local = await model.localTime(of: conversation.chat, member: nil)
        }
    }
}

// MARK: - The per-chat switch (T6)

/// A contact's details: since when, their local time, their full key with
/// its QR code, the time zone switch, and Remove, confirmed in place. A tribe's are `TribeDetailsPanel`.
struct ChatInfoPanel: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    let done: () -> Void

    /// Their local time.
    @State private var local: LocalTime?
    /// Their oldest message here: since when they are a contact.
    @State private var since: Date?
    @State private var removeProblem: String?

    var body: some View {
        DockedPanel(title: String(localized: "Details"), close: done) {
            PanelHero(name: conversation.name) {
                ConversationIcon(conversation: conversation, size: Theme.AvatarSize.xl)
            } lines: {
                if let since {
                    Text("Contact since \(Formatting.date(since))")
                }
                TimelineView(.everyMinute) { context in
                    if let line = model.localTimeLine(local, at: context.date) {
                        Text(line).monospacedDigit()
                    }
                }
            }
            if !conversation.isSignal && !conversation.isNostr {
                ContactKeyCard(pubkey: conversation.chat)
                    .padding(.top, 14)
            }
            if model.showsContactTransportControls(for: conversation) {
                SignalContactSection(conversation: conversation)
                    .padding(.top, 18)
            }
            if !conversation.isSignal && !conversation.isNostr {
                ChatTimeZoneSection(conversation: conversation, tribe: nil)
                    .padding(.top, 18)
            }
        } footer: {
            FormFooter(problem: removeProblem) {
                InlineConfirm(
                    trigger: String(localized: "Remove contact…"), explanation: String(localized: "Remove \(conversation.name) and delete your chat?"),
                    confirm: String(localized: "Remove"), alignment: .trailing
                ) { await remove() }
            }
        }
        .task(id: conversation.chat) { await load() }
    }

    private func remove() async {
        removeProblem = nil
        do {
            try await model.deleteContact(conversation.chat)
        } catch {
            removeProblem = PeelError.problem(error)
        }
    }

    private func load() async {
        let chat = conversation.chat
        since = model.contactSince(chat)
        local = await model.localTime(of: chat, member: nil)
    }
}

/// Whether your time zone goes with what you send in a chat, under a
/// "Time zone" heading, and the zone it comes from, chosen from the same
/// searchable list as the Account's, shown whether sharing is on or not as
/// in the official app. Nothing in a public tribe: it never gets it.
struct ChatTimeZoneSection: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    let tribe: Tribe?

    /// The switch's state (`TimeZoneSharingSwitch`).
    @State private var zone = TimeZoneSharingSwitch()
    @State private var picking = false
    @State private var hovering = false

    private var target: String { conversation.title }

    var body: some View {
        if conversation.offersTimeZoneSwitch(tribe: tribe) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                SectionHeader(String(localized: "Time zone"))
                if let sharing = zone.sharing {
                    FormSwitchRow(
                        label: String(localized: "Share my time zone with \(target)"),
                        isOn: Binding(get: { sharing }, set: { on in
                            Task { await zone.set(on, in: conversation.chat, with: model) }
                        })
                    )
                    zonePicker
                    if let problem = zone.problem {
                        ProblemText(problem)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: conversation.chat) { await zone.load(conversation.chat, with: model) }
        }
    }
}

extension ChatTimeZoneSection {
    /// The zone chosen for this chat, or Automatic, with its offset; opens
    /// the list.
    fileprivate var zonePicker: some View {
        let identifier = zone.identifier
        let shown = identifier.flatMap(TimeZoneOffset.zone) ?? .autoupdatingCurrent
        return HStack(spacing: Theme.Space.sm) {
            Text("Time zone")
                .font(Theme.font(13))
                .foregroundStyle(Theme.secondaryText)
                .fixedSize()
            Button { picking = true } label: {
                HStack(spacing: Theme.Space.sm) {
                    Text(identifier.map(ZonePicker.label) ?? ZonePicker.automatic)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(TimeZoneOffset.format(shown))
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                        .fixedSize()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.secondaryText)
                }
                .font(Theme.font(13))
                .monospacedDigit()
                .dropdownBoxed(hovering: hovering)
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .peelPopover(isPresented: $picking) {
                ZonePicker(chosen: identifier, close: { picking = false }) { chosen in
                    picking = false
                    Task { await zone.setIdentifier(chosen, in: conversation.chat, with: model) }
                }
            }
        }
    }
}

/// A contact's full public key, which names them everywhere: its QR code,
/// the key itself (selectable), and copying either.
private struct ContactKeyCard: View {
    let pubkey: String

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                HStack(alignment: .top, spacing: Theme.Space.md) {
                    QRCodeTile(text: pubkey, label: String(localized: "QR code of their public key"), size: 92, inset: 6)
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        SectionHeader(String(localized: "Public key"))
                        Text(pubkey)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.text)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: Theme.Space.sm) {
                    CopyButton(String(localized: "Copy key"), text: pubkey)
                    CopyButton("Copy QR", systemImage: "qrcode") { QRCode.copyImage(pubkey) }
                }
                .buttonStyle(.peel(.outline))
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
