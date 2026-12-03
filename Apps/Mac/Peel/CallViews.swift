import SwiftUI
import PeelCore
import PeelUI

// MARK: - The card (C1)

/// A call in the timeline, under its sender's run header: audio or video,
/// who is on it, and Join. Colour shows only while someone is on it; with
/// no word from the call server (or an old call) there is no count at all,
/// never a guessed zero; a recent call keeps the line's room empty meanwhile.
struct CallCard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let row: ChatRow
    let link: CallLink
    /// The call you are on elsewhere, while Join asks to leave it (C5).
    @State private var leaving: String?

    static let width: CGFloat = 320
    /// The status line's height, kept empty until the call server answers.
    private static let lineHeight: CGFloat = 24

    var body: some View {
        let message = row.message
        let presence = model.calls.presence(of: link.room)
        let onIt = model.calls.isOnCall(link.room)
        let notSent = message.notSent
        Card(.inset) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 7) {
                            Image(systemName: link.audioOnly ? "phone" : "video")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.secondaryText)
                            Text(link.audioOnly ? String(localized: "Audio call") : String(localized: "Video call"))
                                .font(Theme.font(14, .semibold))
                        }
                        if notSent {
                            line(String(localized: "Not sent"))
                        } else if onIt {
                            who(presence.people ?? [], String(localized: "You're on this call"))
                        } else {
                            switch presence {
                            case .live(let people) where !people.isEmpty:
                                who(people, String(localized: "\(people.count) on the call"))
                            case .live: line(String(localized: "No one on the call"))
                            case .ended: line(String(localized: "Call ended"))
                            case .unknown:
                                // So the card does not grow under the reader when it does.
                                if CallLink.isRecent(message.date) { Color.clear.frame(height: Self.lineHeight) }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                    if notSent {
                        // Never sent again: its room would be stale. Start a new one.
                        Button("Discard") { Task { await model.discard(message) } }
                            .buttonStyle(.peel(.outline, size: .sm))
                            .help("Remove this call, which was never sent")
                    } else if leaving == nil {
                        button(onIt)
                    }
                }
                if let leaving {
                    VStack(spacing: 0) {
                        Theme.divider.frame(height: 1).padding(.bottom, 10)
                        CallSwitchConfirm(
                            other: leaving, joining: true, working: model.calls.joiningRoom == link.room,
                            cancel: { self.leaving = nil }, confirm: join
                        )
                    }
                    .padding(.top, 2)
                }
                if let failure = model.calls.failures[link.room] {
                    Text(failure)
                        .muted()
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, Theme.Space.md)
            .frame(width: Self.width, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(link.audioOnly ? Text("Audio call") : Text("Video call"))
        // Only while the card is drawn, and only for a recent call.
        .task(id: link.room) {
            guard CallLink.mayBeLive(message) else { return }
            await model.calls.watch(link, in: message.chat)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(Theme.font(12))
            .foregroundStyle(Theme.secondaryText)
            .frame(minHeight: Self.lineHeight)
    }

    private func who(_ people: [CallParticipant], _ text: String) -> some View {
        HStack(spacing: 7) {
            if !people.isEmpty { CallPeopleStack(people: people, size: Theme.AvatarSize.md, border: Theme.quote) }
            OnlineDot()
            Text(text)
                .font(Theme.font(12))
                .monospacedDigit()
                .foregroundStyle(Theme.text)
        }
        .frame(minHeight: Self.lineHeight)
    }

    @ViewBuilder private func button(_ onIt: Bool) -> some View {
        if onIt {
            Button("Open") { openWindow(id: CallWindow.id) }
                .buttonStyle(.peel(.outline, size: .sm))
                .help("Bring the call window forward")
        } else {
            let joining = model.calls.joiningRoom == link.room
            Button {
                if let other = model.calls.otherCall(than: link.room) { leaving = other } else { join() }
            } label: {
                Text("Join").buttonProgress(joining)
            }
            .buttonStyle(.peel(.primary, size: .sm))
            .disabled(model.calls.joiningRoom != nil && !joining)
            .help("Join with your microphone and camera off")
        }
    }

    private func join() {
        model.calls.openingWindow({ openWindow(id: CallWindow.id) }) {
            let joined = await model.calls.join(link, in: row.message.chat)
            leaving = nil
            return joined
        }
    }

    /// The call's part of its message menu: the link as it was sent, and
    /// what having it means.
    static func menuEntries(_ link: CallLink) -> [MenuEntry] {
        [
            .copy("Copy call link", text: link.url.absoluteString, systemImage: "link"),
            .view(AnyView(
                Text("Anyone with the link can join")
                    .font(Theme.font(11))
                    .foregroundStyle(Theme.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
            )),
        ]
    }
}

// MARK: - The header (C2)

/// The call button in a chat's header: a menu with Audio call (⌥⌘A) and
/// Video call (⌥⌘V). While a recent call here has someone on it, "● Join · N"
/// joins the newest such call instead, with "Start a new call" behind its
/// chevron. On another call, either asks in place to leave it first (C5).
/// The menu also picks who a call here brings Jamie from: one of the
/// person's Stadeum workspaces, a box Peel is linked to (whose call is
/// encrypted, and may record on the canvas), or none (docs/hive-calls.md).
struct CallHeaderButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.menuPresenter) private var presenter
    @Environment(\.openWindow) private var openWindow
    let chat: String

    /// The phone button's, and the split Join's chevron's: one per trigger.
    @State private var anchor = MenuAnchor()
    @State private var chevron = MenuAnchor()
    /// What waits for "Leave and join" (or start), and the call it leaves.
    @State private var pending: (action: Pending, other: String)?

    private enum Pending {
        case join(CallLink)
        case start(audioOnly: Bool)
    }

    var body: some View {
        // An account with no call server has no calls to start.
        if model.calls.server != nil { content }
    }

    @ViewBuilder private var content: some View {
        let recent = model.calls.recent
        let live = recent.first { model.calls.presence(of: $0.room).isLive }
        HStack(spacing: Theme.Space.sm) {
            if let pending {
                let joining: Bool = if case .join = pending.action { true } else { false }
                CallSwitchConfirm(
                    other: pending.other, joining: joining, inline: true,
                    working: model.calls.joiningRoom != nil || model.calls.startingIn == chat,
                    cancel: { self.pending = nil }, confirm: { run(pending.action) }
                )
            } else if let live {
                pill(live)
            } else {
                IconButton("phone", help: "Start a call", lit: menuOpen, working: model.calls.startingIn == chat) {
                    showMenu(header: false)
                }
                .menuAnchor(anchor)
            }
        }
        // ⌥⌘A and ⌥⌘V start a call from anywhere in the chat.
        .hiddenShortcut(KeyboardShortcut("a", modifiers: [.option, .command]), enabled: model.calls.startingIn == nil) {
            start(audioOnly: true)
        }
        .hiddenShortcut(KeyboardShortcut("v", modifiers: [.option, .command]), enabled: model.calls.startingIn == nil) {
            start(audioOnly: false)
        }
        // A tribe's header is kept when another tribe opens: a question
        // asked in one chat is never answered in the next.
        .onChange(of: chat) { pending = nil }
        // The boxes whose Jamie can join a call now, for the menu.
        .task(id: chat) { await model.readCallBoxes() }
        // The header's own watch, while the chat is open: `CallStore` watches
        // only each chat's newest call, this the next two.
        .task(id: recent.map(\.room)) {
            await withTaskGroup(of: Void.self) { group in
                for link in recent {
                    group.addTask { await model.calls.watch(link, in: chat) }
                }
            }
        }
    }

    private func pill(_ live: CallLink) -> some View {
        let count = model.calls.presence(of: live.room).people?.count ?? 0
        let onIt = model.calls.isOnCall(live.room)
        let joining = model.calls.joiningRoom == live.room
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        // One outline box split in two: Join as a ghost `.sm` button, the
        // chevron as a ghost icon button.
        return HStack(spacing: 0) {
            Button {
                ask(.join(live), leaving: model.calls.otherCall(than: live.room))
            } label: {
                HStack(spacing: 7) {
                    OnlineDot()
                    Text(onIt ? String(localized: "Open · \(count)") : String(localized: "Join · \(count)"))
                        .monospacedDigit()
                }
                .buttonProgress(joining || model.calls.startingIn == chat)
            }
            .buttonStyle(.peel(.ghost, size: .sm))
            .disabled(model.calls.joiningRoom != nil && !joining)
            .help(onIt ? Text("Bring the call window forward") : Text("Join the newest live call"))
            .accessibilityLabel(onIt ? Text("Open the call, \(count) on it") : Text("Join the call, \(count) on it"))
            Theme.inputBorder.frame(width: 1, height: PeelButton.Size.sm.height)
            IconButton(help: "Start a new call", lit: menuOpen) {
                showMenu(header: true)
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
            }
            .menuAnchor(chevron)
        }
        .background(Theme.fieldFill, in: shape)
        .overlay { shape.strokeBorder(Theme.inputBorder) }
    }

    private var menuSource: AnyHashable { "call-\(chat)" }

    /// Its menu is open: the button that opened it is lit.
    private var menuOpen: Bool { presenter?.isOpen(from: menuSource) == true }

    /// The menu's entries. Choosing a Jamie or the canvas option keeps the menu
    /// open (it redraws with the new choice checked), so the options can be
    /// set and the call started without opening the menu again.
    private func menuEntries(header: Bool) -> [MenuEntry] {
        let jamie = model.callJamie(in: chat)
        let with = jamie.map { String(localized: "With Jamie from \(model.name(of: $0))") }
        let items: [MenuEntry] = [
            .button("Audio call", subtitle: with, systemImage: "phone", shortcut: .optionCommand("a")) { start(audioOnly: true) },
            .button("Video call", subtitle: with, systemImage: "video", shortcut: .optionCommand("v")) { start(audioOnly: false) },
        ]
        let jamies = model.callJamies(in: chat)
        let picks: [MenuEntry] = jamies.isEmpty ? [] : [.header("Jamie")]
            + jamies.map { choice in
                .button(model.name(of: choice), checked: choice == jamie, keepOpen: true) { model.calls.pickJamie(choice.source, in: chat) }
            }
            + [.button("No Jamie", checked: jamie == nil, keepOpen: true) { model.calls.pickJamie(.noJamie, in: chat) }]
        // A box's Jamie may keep what is said on its canvas.
        let records = model.calls.recordsOnCanvas.contains(chat)
        let canvas: [MenuEntry] = model.offersRecording(in: chat)
            ? [.button("Record on the canvas", checked: records, keepOpen: true) { model.calls.setRecordsOnCanvas(!records, in: chat) }]
            : []
        return .sections((header ? [.header("Start a new call")] : []) + items, picks, canvas)
    }

    private func showMenu(header: Bool) {
        presenter?.show(
            menuEntries(header: header), at: header ? chevron : anchor, source: menuSource,
            rebuild: { menuEntries(header: header) }
        )
        // A box that got ready since is in the menu next time.
        Task { await model.readCallBoxes() }
    }

    private func start(audioOnly: Bool) {
        ask(.start(audioOnly: audioOnly), leaving: model.calls.otherCall(than: nil))
    }

    /// Runs `action` at once, or first asks to leave the call you are on.
    private func ask(_ action: Pending, leaving other: String?) {
        if let other { pending = (action, other) } else { run(action) }
    }

    private func run(_ action: Pending) {
        model.calls.openingWindow({ openWindow(id: CallWindow.id) }) {
            let done = switch action {
            case .join(let link): await model.calls.join(link, in: chat, failureInChat: true)
            case .start(let audioOnly):
                await model.calls.start(in: chat, audioOnly: audioOnly, jamie: model.callJamie(in: chat))
            }
            pending = nil
            return done
        }
    }
}

// MARK: - Switching calls (C5)

/// The in-place confirm when joining or starting a call while on another:
/// "Leave the call in #design and join?", Cancel and the blue commit.
struct CallSwitchConfirm: View {
    let other: String
    /// Joining a call, or else starting one.
    let joining: Bool
    /// One line, for the header; the card stacks it.
    var inline = false
    let working: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        let text = joining ? Text("Leave the call in \(other) and join?") : Text("Leave the call in \(other) and start a new one?")
        let commit = joining ? String(localized: "Leave and join") : String(localized: "Leave and start")
        let buttons = HStack(spacing: Theme.Space.sm) {
            Button("Cancel", action: cancel)
                .buttonStyle(.peel(.outline, size: .sm))
            Button(action: confirm) { Text(commit).buttonProgress(working) }
                .buttonStyle(.peel(.primary, size: .sm))
                .disabled(working)
        }
        Group {
            if inline {
                HStack(spacing: 10) {
                    text.lineLimit(1).truncationMode(.middle)
                    buttons
                }
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    text.fixedSize(horizontal: false, vertical: true)
                    buttons.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .font(Theme.font(13))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Switch calls")
    }
}

/// Joining a call your other device is already on, asked before this device
/// connects: "Switch to this device" takes the call (the other leaves), "Stay
/// on both devices" keeps both, and Cancel joins nothing. Modelled on
/// `CallSwitchConfirm`.
struct CallDeviceConfirm: View {
    let cancel: () -> Void
    let stay: () -> Void
    let switchHere: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("You are already on this call on another of your devices.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Space.sm) {
                Button("Cancel", action: cancel)
                    .buttonStyle(.peel(.ghost, size: .sm))
                Spacer(minLength: 0)
                Button("Stay on both devices", action: stay)
                    .buttonStyle(.peel(.outline, size: .sm))
                Button("Switch to this device", action: switchHere)
                    .buttonStyle(.peel(.primary, size: .sm))
            }
        }
        .font(Theme.font(13))
        .padding(Theme.Space.md)
        .background(Theme.callBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your other device is on this call")
    }
}

// MARK: - On a call (C4)

/// At the foot of the sidebar while you are on a call, like a huddle bar:
/// the chat, the running time, who is on it, Mute, "Return to call" and Leave.
struct OnCallBar: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let call: CallSession

    var body: some View {
        let people = call.people
        Card(.inset) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    OnlineDot(color: call.state == .connected ? Theme.confirmed : Theme.secondaryText)
                    ChatTitle(title: call.title)
                        .font(Theme.font(13, .bold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    CallStatusText(call: call, size: 12)
                }
                HStack(spacing: 7) {
                    if call.isRecording { RecordingIndicator() }
                    CallPeopleStack(people: people, size: Theme.AvatarSize.sm, border: Theme.quote)
                    Text(people.count == 1 ? String(localized: "Only you") : String(localized: "\(people.count) on the call"))
                        .font(Theme.font(12))
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                .frame(minHeight: 20)
                HStack(spacing: 6) {
                    let label = call.micOn ? String(localized: "Mute") : String(localized: "Unmute")
                    // Pushed in while muted, as in the call window and the floating bar.
                    CallControlBox(height: PeelButton.Size.sm.height, kind: call.micOn ? .plain : .held) {
                        Button(action: call.toggleMicrophone) {
                            Image(systemName: call.micOn ? "mic" : "mic.slash").font(.system(size: 13))
                        }
                        .buttonStyle(CallControlPart(width: PeelButton.Size.sm.height))
                        .disabled(call.micAccess == .refused)
                        .keyboardShortcut("a", modifiers: [.command, .shift])
                        .help(Text("\(label) (⌘⇧A)"))
                        .accessibilityLabel(label)
                    }
                    Button { openWindow(id: CallWindow.id) } label: {
                        Label("Return to call", systemImage: "arrow.up.forward.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.peel(.outline, size: .sm))
                    .help("Bring the call window forward")
                    Button { model.calls.leave() } label: {
                        Image(systemName: "phone.down.fill").font(.system(size: 12))
                    }
                    .buttonStyle(.peel(.destructive, size: .sm))
                    .help("Leave the call")
                    .accessibilityLabel("Leave the call")
                }
            }
            .padding(.vertical, 10)
            .padding(.leading, Theme.Space.md)
            .padding(.trailing, 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("On a call in \(call.title)")
    }
}

// MARK: - Jamie picker in the call chat

/// A card shown at the top of the call chat to let the person choose who
/// calls in this chat bring Jamie from: a Stadeum workspace or a box
/// (`AppModel.callJamies`). Shows what the room has: Jamie's source while
/// Jamie is in the call, No Jamie otherwise; No Jamie takes Jamie out.
struct JamiePickCard: View {
    @Environment(AppModel.self) private var model
    let call: CallSession
    let jamies: [CallJamie]

    private var selection: String {
        guard call.jamieShown else { return "" }
        return model.callJamie(in: call.chat)?.id ?? jamies.first?.id ?? ""
    }

    var body: some View {
        let options: [(value: String, label: String)] = [("", String(localized: "No Jamie"))]
            + jamies.map { (value: $0.id, label: model.name(of: $0)) }
        Card(.inset) {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryText)
                // Never wraps or shrinks: the picker beside it truncates instead.
                Text("Jamie")
                    .font(Theme.font(13, .semibold))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 0)
                // What the room has, not the start preference: Jamie's source
                // while Jamie is in the call, else No Jamie.
                PeelDropdown(selection: selection, options: options) { id in
                    if id.isEmpty, call.jamieInCall {
                        Task { await call.removeJamie { room in try await model.removeJamie(room: room, in: call.chat) } }
                    } else if !call.jamieInCall {
                        // Not in the call: only what the next call brings.
                        model.calls.pickJamie(JamieSource(id: id), in: call.chat)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, Theme.Space.sm)
        }
    }
}
