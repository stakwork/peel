import SwiftUI
import PeelCore
import PeelUI

/// Create a tribe, or edit one this account owns: what the Mac app's tribe
/// form sets, in the form system's sections (Basics, Pricing, Access).
/// Prices in sats and the escrow time in hours, as people think of them;
/// the engine sends msat and milliseconds. Editing also holds Delete, its
/// own section, confirmed in place.
struct TribeSettingsForm: View {
    @Environment(AppModel.self) private var model
    /// The tribe being edited, or nil to create one.
    let editing: Tribe?
    let done: () -> Void

    /// What is typed, and what the tribe had (`TribeSettingsDraft`).
    @State private var draft = TribeSettingsDraft()
    @State private var uploadingImage = false
    /// What is on its way: Create or Save (which spins), or Delete.
    @State private var working: Action?
    @State private var problem: String?
    /// What is wrong with one field, shown under it until a field changes.
    @State private var fieldProblem: TribeSettingsDraft.FieldProblem?

    private enum Action { case save, delete }
    private typealias Field = TribeSettingsDraft.Field

    private var loaded: Bool { editing == nil || draft.original != nil }

    var body: some View {
        // Its own buttons do not close it while a save or delete runs.
        Panel(editing.map { String(localized: "Edit #\($0.displayName)") } ?? String(localized: "Create a tribe"), close: { if working == nil { done() } }) {
            if loaded {
                fields
                if let editing {
                    FormDestructiveSection(
                        trigger: String(localized: "Delete tribe…"), prompt: String(localized: "Delete #\(editing.displayName) for everyone?"), confirm: String(localized: "Delete")
                    ) {
                        await delete()
                    }
                    .disabled(working == .save)
                }
            } else if problem == nil {
                TribeServerProgress().padding(.vertical, Theme.Space.md)
            }
        } footer: {
            FormFooter(problem: problem) {
                Button("Cancel", action: done)
                    .buttonStyle(.peel(.outline))
                    .disabled(working != nil)
                Button { Task { await save() } } label: {
                    Text(editing == nil ? String(localized: "Create") : String(localized: "Save")).buttonProgress(working == .save)
                }
                .buttonStyle(.peel(.primary))
                .keyboardShortcut(.defaultAction)
                // Not off while it saves, so it keeps its fill under the
                // spinner; `save` ignores a second click.
                .disabled(working == .delete || !loaded || draft.name.trimmed.isEmpty || uploadingImage)
            }
        }
        .onChange(of: draft.typedFields) {
            if fieldProblem != nil { fieldProblem = nil }
        }
        .task { await load() }
    }

    @ViewBuilder private var fields: some View {
        FormSection(String(localized: "Basics")) {
            FormItem(label: String(localized: "Name"), problem: problem(.name)) {
                FormTextField(label: String(localized: "Name"), prompt: String(localized: "Required"), text: $draft.name, problem: problem(.name) != nil)
            }
            FormItem(label: String(localized: "What it is about")) {
                FormTextField(label: String(localized: "What it is about"), text: $draft.summary, axis: .vertical)
            }
            FormItem(label: String(localized: "Image"), problem: problem(.photo)) {
                PictureField(
                    picture: TribeIcon(
                        name: draft.name.trimmed.nilIfEmpty ?? "?", url: draft.photoURL.nilIfEmpty,
                        pubkey: editing?.pubkey ?? "", size: Theme.AvatarSize.xl
                    ).avatar,
                    upload: { draft.photoURL = try await model.uploadPicture($0) },
                    remove: draft.photoURL.isEmpty ? nil : .now { draft.photoURL = "" },
                    uploading: $uploadingImage
                )
            }
        }
        FormSection(String(localized: "Pricing")) {
            // Two to a line. Under a price, what members actually pay when it is more.
            let pay = draft.membersPay
            HStack(alignment: .top, spacing: Theme.Space.md) {
                amountItem(String(localized: "Price to join"), helper: pay.toJoin, text: $draft.priceToJoin, unit: "sats", field: .priceToJoin)
                amountItem(String(localized: "Price per message"), helper: pay.perMessage, text: $draft.pricePerMessage, unit: "sats",
                           field: .pricePerMessage)
            }
            HStack(alignment: .top, spacing: Theme.Space.md) {
                amountItem(String(localized: "Escrow per message"), helper: String(localized: "Held, then paid back"), text: $draft.escrow, unit: "sats", field: .escrow)
                amountItem(String(localized: "Paid back after"), text: $draft.escrowHours, unit: "hours", field: .escrowHours)
            }
        }
        FormSection(String(localized: "Access")) {
            FormSwitchRow(label: String(localized: "Private"), detail: String(localized: "You approve who joins."), isOn: $draft.isPrivate)
            FormSwitchRow(label: String(localized: "Unlisted"), detail: String(localized: "Only people with the link can join."), isOn: $draft.unlisted)
            FormSwitchRow(label: String(localized: "Allow anyone to pin messages"), detail: String(localized: "Any member can pin or unpin a message."), isOn: $draft.allowAnyonePin)
        }
    }

    private func amountItem(
        _ label: String, helper: String? = nil, text: Binding<String>, unit: String, field: Field
    ) -> some View {
        let problem = problem(field)
        return FormItem(label: label, helper: helper, problem: problem) {
            FormNumberField(label: label, text: text, unit: unit, problem: problem != nil)
        }
    }

    private func problem(_ field: Field) -> String? {
        fieldProblem?.field == field ? fieldProblem?.text : nil
    }

    private func load() async {
        guard let editing else { return }
        do {
            draft = TribeSettingsDraft(try await model.tribeSettings(editing.pubkey))
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "load the tribe"))
        }
    }

    private func save() async {
        guard working == nil, !uploadingImage else { return }
        working = .save
        defer { working = nil }
        problem = nil
        fieldProblem = nil
        do {
            if let editing {
                try await model.updateTribe(editing.pubkey, try draft.settings())
            } else {
                try await model.createTribe(try draft.settings())
            }
            done()
        } catch {
            switch TribeSettingsDraft.saveProblem(error, creating: editing == nil) {
            case .field(let field): fieldProblem = field
            case .form(let text): problem = text
            }
        }
    }

    private func delete() async {
        guard let editing, working == nil else { return }
        working = .delete
        defer { working = nil }
        do {
            try await model.deleteTribe(editing.pubkey)
            done()
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "delete the tribe"))
        }
    }
}

/// While a tribes server is asked.
struct TribeServerProgress: View {
    var body: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text("Loading…")
                .muted()
        }
    }
}

/// Approve and Decline for a request to join. Once an answer has gone out
/// they stay off (each answer costs the tribe's price), showing what was
/// sent until the tribe's copy of it replaces this row. An answer the
/// model already knows is on its way (`answering`) shows the same, with no
/// buttons: Peel approving Jamie by itself, or one sent before the row
/// was drawn again.
struct JoinRequestButtons: View {
    /// The answer on its way as the model has it (`AppModel.joinAnswers`):
    /// true to approve. Nil with none, and where the model keeps none (Members).
    var answering: Bool?
    /// Returns whether the answer went out.
    let answer: (_ approve: Bool) async -> Bool

    /// The answer on its way, as `sent`: true to approve, false to decline.
    @State private var sending: Bool?
    @State private var sent: Bool?

    var body: some View {
        HStack(spacing: 10) {
            if let sent = answering ?? sent {
                Text(sent ? String(localized: "Approving…") : String(localized: "Declining…"))
                    .foregroundStyle(Theme.secondaryText)
            } else {
                Button { run(false) } label: { Text("Decline").buttonProgress(sending == false, size: .mini) }
                    .foregroundStyle(Theme.secondaryText)
                Button { run(true) } label: { Text("Approve").buttonProgress(sending == true, size: .mini) }
                    .foregroundStyle(Theme.accent)
            }
        }
        .buttonStyle(.plain)
        .font(Theme.font(12, .medium))
        .disabled(sending != nil)
    }

    private func run(_ approve: Bool) {
        sending = approve
        Task {
            if await answer(approve) { sent = approve }
            sending = nil
        }
    }
}

/// "Name wants to join", in a private tribe's chat, with the owner's answer
/// or the buttons to give one, as the Mac app shows requests inline.
struct JoinRequestNote: View {
    @Environment(AppModel.self) private var model
    let message: Message
    /// Who asks (the row's sender).
    let sender: Sender
    /// Whether the owner approved, once answered.
    let approved: Bool?
    let canAnswer: Bool

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Text("\(sender.name) wants to join")
            if let approved {
                Text(approved ? String(localized: "· Approved") : String(localized: "· Declined"))
            } else if canAnswer {
                JoinRequestButtons(answering: message.uuid.flatMap { model.joinAnswers[$0] }) { approve in
                    await model.answerJoinRequest(message, approve: approve)
                }
            }
        }
        .font(Theme.font(12))
        .foregroundStyle(Theme.secondaryText)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
    }
}

/// The message the owner pinned, under the tribe's header, read from
/// storage however old (Tom, Q5); the Mac app shows it only when it is
/// among the messages loaded.
struct PinnedMessageBar: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let tribe: Tribe

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "pin.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
            Text(model.sender(of: message).label)
                .font(Theme.font(12, .medium))
            Text(message.preview)
                .font(Theme.font(12))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
                .help(message.shownText.nilIfEmpty ?? message.preview)
            Spacer(minLength: 8)
            if tribe.canPin {
                Button("Unpin") { Task { await model.pin(nil, in: tribe.pubkey) } }
                    .buttonStyle(.plain)
                    .font(Theme.font(12, .medium))
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, 7)
        .background(Theme.panel)
        .overlay(alignment: .bottom) { Theme.divider.frame(height: 1) }
        // Unpin keeps its own clicks; anywhere else goes to the message.
        .contentShape(Rectangle())
        .onTapGesture { model.focus(on: message) }
        .peelMenu {
            var entries: [MenuEntry] = []
            if let text = message.shownText.nilIfEmpty {
                entries.append(.copyText(text))
            }
            if tribe.canPin {
                entries.append(.button("Unpin from top of tribe", systemImage: "pin.slash") {
                    Task { await model.pin(nil, in: tribe.pubkey) }
                })
            }
            return entries
        }
    }
}

/// In place of the composer when this account cannot post: waiting for
/// approval, declined, removed, or the tribe deleted. Removing it from Peel
/// is confirmed in place; a failure shows in the chat's notice above.
struct TribeStatusBar: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    let tribe: Tribe

    private var text: String {
        switch tribe.status {
        case .pending: String(localized: "Waiting for the owner to approve you.")
        case .rejected: String(localized: "The owner declined your request.")
        case .removed: String(localized: "The owner removed you.")
        case .deleted: String(localized: "The owner deleted this tribe.")
        case .active: String(localized: "You are not in this tribe.")
        }
    }

    var body: some View {
        Callout(detail: text, icon: tribe.status == .pending ? .progress : nil) {
            if let exit = tribe.exit {
                InlineConfirm(trigger: exit.title, confirm: exit.confirm(conversation.name)) {
                    await model.leave(tribe.pubkey)
                }
            }
        }
        .padding(.horizontal, Theme.Space.xl)
        .padding(.top, 6)
        .padding(.bottom, Theme.Space.lg)
    }
}

/// Tribe messages that mention you, newest first, followed while this is
/// open. Clicking one opens its tribe.
struct MentionsView: View {
    @Environment(AppModel.self) private var model
    @State private var mentions: [Message] = []
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            DetailHeader(title: String(localized: "Mentions")) {
                EmptyView()
            } trailing: {
                PagePinButton(page: .mentions)
            }
            if mentions.isEmpty {
                EmptyState(problem ?? String(localized: "No mentions yet."))
            } else {
                let names = Dictionary(model.conversations.map { ($0.chat, $0.name) }, uniquingKeysWith: { $1 })
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(mentions) { message in
                            MentionRow(message: message, tribeName: names[message.chat])
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, 10)
                }
            }
        }
        .task {
            do {
                guard let updates = model.mentionUpdates() else { return }
                for try await rows in updates { mentions = rows }
            } catch {
                problem = PeelError.problem(error, couldNot: String(localized: "load mentions"))
            }
        }
    }
}

private struct MentionRow: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let tribeName: String?

    var body: some View {
        let sender = Sender(member: message)
        ListRow(size: .md, alignment: .top, action: { model.focus(on: message) }) {
            Avatar(name: sender.avatarName, url: sender.photoURL, size: Theme.AvatarSize.lg, hue: sender.hue)
        } title: {
            HStack(spacing: 6) {
                Text(sender.name)
                    .font(Theme.font(13, .medium))
                    .foregroundStyle(sender.hue.name)
                Text("in #\(tribeName ?? String(message.chat.prefix(12)))")
                    .muted()
                Spacer(minLength: 8)
                Text(Formatting.dateAndTime(message.date))
                    .font(Theme.font(11))
                    .monospacedDigit()
                    .foregroundStyle(Theme.secondaryText)
            }
        } detail: {
            Text(LinkText.attributed(message.shownText, myAliases: model.mentionAliases(in: message.chat)))
                .font(Theme.font(14))
                .foregroundStyle(Theme.text)
                .lineLimit(4)
                .multilineTextAlignment(.leading)
                .padding(.top, 1)
        } trailing: {
            EmptyView()
        }
        .peelMenu {
            var entries: [MenuEntry] = [.button("Open in #\(tribeName ?? "tribe")", systemImage: "number") {
                model.focus(on: message)
            }]
            if let text = message.shownText.nilIfEmpty {
                entries.append(.copyText(text))
            }
            return entries
        }
    }
}
