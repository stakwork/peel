import PeelCore
import PeelUI
import SwiftUI

// A conversation's rows on the phone (docs/design/iphone.md, screen 2): the
// Mac's flat rows (`MessageRow`, `PaymentRow`, `PaymentRequestRow` in
// `MessageViews` and `PaymentChatRows`) over the same `ChatRow`s, at the
// phone's sizes and with touch in place of hover. What a row offers is
// `MessageActions`; its menu and VoiceOver's actions both read it.

/// The photo column and its gap, as on the Mac.
enum RowMetrics {
    static let avatar: CGFloat = 32
    static let gutter: CGFloat = 10
    /// Where a row's text starts: the side gutter, the photo column and its gap.
    static var textInset: CGFloat { Theme.phoneGutter + avatar + gutter }
}

/// One row of a conversation or a thread, by its kind.
struct ConversationRow: View, Equatable {
    let row: ChatRow
    let composer: ComposerID
    var flashed = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.row == b.row && a.composer == b.composer && a.flashed == b.flashed
    }

    var body: some View {
        switch row.kind {
        case .message:
            VStack(spacing: 0) {
                if !row.agentTools.isEmpty { AgentToolLines(tools: row.agentTools) }
                MessageRowView(row: row, composer: composer, flashed: flashed)
                if row.showsMessageFooter {
                    if !row.agentArtifacts.isEmpty { AgentArtifactLines(artifacts: row.agentArtifacts, inTribe: row.inTribe) }
                    if row.strutProposals != nil { TribeProposalCards(row: row) }
                }
            }
        case .textChunk(let parentID, let text, _, let isLast):
            VStack(spacing: 0) {
                MessageChunkRowView(row: row, parentID: parentID, text: text, isLast: isLast, composer: composer, flashed: flashed)
                if isLast {
                    if !row.agentArtifacts.isEmpty { AgentArtifactLines(artifacts: row.agentArtifacts, inTribe: row.inTribe) }
                    if row.strutProposals != nil { TribeProposalCards(row: row) }
                }
            }
        case .payment:
            PaymentRowView(row: row, composer: composer, flashed: flashed)
        case .paymentRequest:
            RequestRowView(row: row, composer: composer, flashed: flashed)
        case .request:
            JoinRequestRow(message: row.message, sender: row.sender, approved: row.approved)
        case .note:
            RowNote(text: row.message.membershipNote(by: row.sender))
        case .control(let line):
            if let reads = row.reads {
                // A read still on the Mac stands for the line.
                AgentRequestLine(label: reads.summary, request: reads.waiting)
            } else if let request = row.agentRequest {
                AgentRequestLine(label: request.label, request: request)
            } else {
                RowNote(text: line)
            }
        case .missingOriginal:
            RowNote(text: String(localized: "Original message not available"), italic: true)
        case .replies(let count):
            RepliesLine(count: count)
        }
    }
}

// MARK: - A message

/// Tap a row that has a thread (a summary, 3+ messages) to open the thread.
private struct OpensThread: ViewModifier {
    @Environment(AppModel.self) private var model
    let summary: ThreadSummary?

    func body(content: Content) -> some View {
        if let summary {
            content
                .contentShape(Rectangle())
                .onTapGesture { model.openThread(ThreadRef(chat: summary.chat, uuid: summary.uuid)) }
        } else {
            content
        }
    }
}

/// A message as a flat row: on a run's first row the photo, the name in
/// the sender's colour and the time; the rest of the run under it. Yours
/// on a faint accent tint. Long press for its menu, swipe right to reply; a
/// row with a thread summary opens the thread on tap; for VoiceOver, one element with the menu as its actions.
struct MessageRowView: View {
    @Environment(AppModel.self) private var model
    let row: ChatRow
    let composer: ComposerID
    var flashed = false

    private var message: Message { row.message }

    var body: some View {
        // A pending send becomes retryable after a timeout with no change
        // to the row, so it redraws once when that passes.
        let retryableAt = message.delivery == .pending
            ? message.date.addingTimeInterval(Message.confirmationTimeout + 0.5) : nil
        TimelineView(.redrawing(at: retryableAt)) { context in
            content(now: context.date)
        }
    }

    private func content(now: Date) -> some View {
        let retryable = message.isRetryable(now: now)
        let actions = MessageActions(row: row, composer: composer, model: model, now: now)
        return RowFrame(row: row, flashed: flashed) {
            // The agent's messages in its DM: Peel's logo and AGENT, as on the Mac.
            if row.startsRun, row.byAgent {
                PeelLogo(size: RowMetrics.avatar)
            } else if row.startsRun {
                Avatar(name: row.sender.avatarName, url: row.sender.photoURL, size: RowMetrics.avatar, hue: row.sender.hue)
            }
        } content: {
            if row.startsRun { RunHeaderLine(row: row) }
            MessageBodyView(row: row)
                .opacity(message.isSending(now: now) ? 0.6 : 1)
            if row.showsMessageFooter {
                if let boosts = row.boosts {
                    BoostLineView(boosts: boosts, chat: message.chat, inTribe: row.inTribe, showsChip: !message.deleted)
                }
                if let summary = row.summary {
                    ThreadSummaryButton(summary: summary, inTribe: row.inTribe)
                }
                if retryable {
                    UndeliveredLine(message: message)
                } else if message.delivery == .pending, message.mayHavePaid {
                    WaitingLine(since: message.date, what: message.type == MessageType.call ? String(localized: "Call") : String(localized: "Message"))
                }
            }
        }
        .messageActions(actions, spoken: spoken)
        .modifier(OpensThread(summary: row.showsMessageFooter ? row.summary : nil))
    }

    /// One VoiceOver element: who, when, what, then boosts and replies.
    private var spoken: String {
        var parts = [row.sender.label, Formatting.time(row.date)]
        if let quote = row.quote, case .message(let parent, let sender) = quote {
            parts.append(String(localized: "replying to \(sender.label): \(parent.preview)"))
        }
        parts.append(row.images.count > 1 ? String(localized: "\(row.images.count) images") : message.preview)
        if let boosts = row.boosts, boosts.count > 0, !message.deleted {
            parts.append(String(localized: "boosted \(Sats.format(msat: boosts.totalMsat))"))
        }
        if let summary = row.summary { parts.append(Formatting.replies(summary.count)) }
        if message.isRetryable() { parts.append(String(localized: "not delivered")) }
        return parts.joined(separator: ", ")
    }
}

/// One continuation chunk of an expanded long message on the phone, drawn
/// seamlessly beneath its head row so `UITableView` virtualizes its lines.
private struct MessageChunkRowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.listRowExpanding) private var expanding
    let row: ChatRow
    let parentID: String
    let text: String
    let isLast: Bool
    let composer: ComposerID
    var flashed = false

    private var message: Message { row.message }

    var body: some View {
        let retryableAt = isLast && message.delivery == .pending
            ? message.date.addingTimeInterval(Message.confirmationTimeout + 0.5) : nil
        TimelineView(.redrawing(at: retryableAt)) { context in
            content(now: context.date)
        }
    }

    private func content(now: Date) -> some View {
        let retryable = isLast && message.isRetryable(now: now)
        let actions = MessageActions(row: row, composer: composer, model: model, now: now)
        let tribeLink: TribeLink? = if case .tribe(let link) = row.card?.link { link } else { nil }
        return RowFrame(row: row, flashed: flashed, topPadding: Theme.Space.xs) {
            EmptyView()
        } content: {
            MessageText(text: text, chat: message.chat, size: PhoneFont.message.size, expandable: false)
                .opacity(message.isSending(now: now) ? 0.6 : 1)
            if isLast {
                LongMessageToggle.showLess {
                    expanding(parentID)
                    model.toggleExpandedMessage(parentID)
                }
                if let link = tribeLink {
                    TribeLinkCard(link: link)
                }
                if let boosts = row.boosts {
                    BoostLineView(boosts: boosts, chat: message.chat, inTribe: row.inTribe, showsChip: !message.deleted)
                }
                if let summary = row.summary {
                    ThreadSummaryButton(summary: summary, inTribe: row.inTribe)
                }
                if retryable {
                    UndeliveredLine(message: message)
                } else if message.delivery == .pending, message.mayHavePaid {
                    WaitingLine(since: message.date, what: message.type == MessageType.call ? String(localized: "Call") : String(localized: "Message"))
                }
            }
        }
        .messageActions(actions, spoken: text)
        .modifier(OpensThread(summary: isLast ? row.summary : nil))
    }
}

/// The row's shape: the photo column, then the body, the tint behind
/// yours, lit for a moment when jumped to.
struct RowFrame<Leading: View, Content: View>: View {
    let row: ChatRow
    var flashed = false
    var topPadding: CGFloat? = nil
    @ViewBuilder let leading: Leading
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: RowMetrics.gutter) {
            // The column keeps its width under a run's later rows, which have no photo.
            ZStack(alignment: .top) {
                Color.clear.frame(height: 1)
                leading
            }
            .frame(width: RowMetrics.avatar)
            VStack(alignment: .leading, spacing: 3) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.phoneGutter)
        .padding(.top, topPadding ?? (row.startsRun ? 8 : 3))
        .padding(.bottom, row.continuesTextBelow ? 0 : (row.endsRun ? 5 : 9))
        .background {
            if flashed {
                Theme.selection.opacity(0.45)
            } else if row.message.fromMe {
                Theme.accent.opacity(0.07)
            }
        }
        // Times and greys on the tint are `secondaryText` (iphone.md).
        .environment(\.surface, row.message.fromMe ? .raised : .background)
        .contentShape(Rectangle())
    }
}

/// The name in the sender's colour and the time, once per run. A payment
/// puts its headline in the name's place; the agent is named with AGENT.
struct RunHeaderLine: View {
    @Environment(\.surface) private var surface
    let row: ChatRow
    var headline: Text?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let headline {
                headline
            } else {
                Text(row.sender.name)
                    .phoneFont(.name)
                    .foregroundStyle(row.byAgent ? Theme.text : row.sender.hue.name)
                    .lineLimit(1)
                if row.byAgent { AgentTag().alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 } }
            }
            Text(Formatting.time(row.message.date))
                .phoneFont(.time)
                .monospacedDigit()
                .foregroundStyle(Theme.quietText(on: surface))
                .fixedSize()
            if row.message.fromMe {
                DeliveredBolt(delivered: row.message.delivery == .delivered)
            }
        }
    }
}

/// The green bolt after the time on a delivered message of ours, in a
/// `.firstTextBaseline` row. Its centre goes to the middle of the time's
/// capitals and digits, from that font's own metrics. Laid out on every
/// message of ours, so nothing moves when it arrives: it grows in as the
/// server confirms (`arrival`), and a row drawn delivered shows it at once.
struct DeliveredBolt: View {
    let delivered: Bool
    /// The time's font beside it, `PhoneTheme`'s `.time` (12).
    private static let timeCapHeight = UIFont.systemFont(ofSize: 12).capHeight

    var body: some View {
        Image(systemName: "bolt.fill")
            .font(.system(size: 9))
            .foregroundStyle(Theme.confirmed)
            .arrival(delivered, mark: true)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + Self.timeCapHeight / 2 }
            .accessibilityLabel("Delivered")
            .accessibilityHidden(!delivered)
    }
}

/// A message's body: the quote, a GIF or the attachment, the call, then the
/// text through the shared renderer.
struct MessageBodyView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.listRowExpanding) private var expanding
    let row: ChatRow

    var body: some View {
        let message = row.message
        let tribeCard: (link: TribeLink, text: String)? = if case .tribe(let link) = row.card?.link, let card = row.card {
            (link, card.text)
        } else {
            nil
        }
        let text = tribeCard?.text ?? message.shownText
        if message.deleted {
            Label("This message has been deleted", systemImage: "trash")
                .phoneFont(.secondary)
                .italic()
                .foregroundStyle(Theme.secondaryText)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let quote = row.quote { QuoteBox(quote: quote) }
                if let giphy = row.giphy { GiphyPicture(giphy: giphy) }
                if message.attachmentKind != nil { AttachmentBlock(row: row) }
                if let call = row.call {
                    CallBlock(link: call, message: message)
                } else {
                    switch row.textLayout {
                    case .collapsed(let preview):
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            MessageText(text: preview.text, chat: message.chat, size: PhoneFont.message.size, expandable: false)
                            LongMessageToggle.showMore(preview: preview) {
                                expanding(row.id)
                                model.toggleExpandedMessage(row.id)
                            }
                        }
                    case .expanded(let firstChunk, _):
                        MessageText(text: firstChunk, chat: message.chat, size: PhoneFont.message.size, expandable: false)
                    case nil where !text.isEmpty:
                        MessageText(text: text, chat: message.chat, size: PhoneFont.message.size, expandable: false)
                    case nil:
                        EmptyView()
                    }
                }
                if row.showsMessageFooter, let link = tribeCard?.link {
                    TribeLinkCard(link: link)
                }
            }
        }
    }
}

/// The message a reply answers: who and what, one line, on `quote`. Tap
/// to go to it.
struct QuoteBox: View {
    @Environment(\.goToMessage) private var goTo
    let quote: Quote

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        switch quote {
        case .missing:
            Text("Original message not available")
                .phoneFont(.secondary)
                .italic()
                .foregroundStyle(Theme.secondaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.quote, in: shape)
        case .message(let parent, let sender):
            Button { goTo(parent) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(sender.label)
                        .phoneFont(PhoneFont.secondary.weight(.semibold))
                        .foregroundStyle(sender.hue.name)
                    Text(parent.preview)
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.quote, in: shape)
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Goes to the message")
        }
    }
}

/// A call message: the call card's words, and Join (or Open, on this call)
/// through the model, asking first to leave a call you are on.
private struct CallBlock: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    @State private var pending: PendingCall?
    let link: CallLink
    let message: Message

    private var chat: String { message.chat }

    var body: some View {
        let presence = model.calls.presence(of: link.room)
        let onIt = model.calls.isOnCall(link.room)
        PhoneCard {
            HStack(spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: Theme.Space.sm) {
                        Image(systemName: link.audioOnly ? "phone.fill" : "video.fill")
                            .foregroundStyle(Theme.secondaryText)
                            .accessibilityHidden(true)
                        Text(link.audioOnly ? String(localized: "Audio call") : String(localized: "Video call"))
                            .phoneFont(.row)
                            .foregroundStyle(Theme.text)
                    }
                    if message.notSent {
                        status(String(localized: "Not sent"))
                    } else if onIt {
                        who(presence.people ?? [], String(localized: "You're on this call"))
                    } else {
                        switch presence {
                        case .live(let people) where !people.isEmpty:
                            who(people, String(localized: "\(people.count) on the call"))
                        case .live: status(String(localized: "No one on the call"))
                        case .ended: status(String(localized: "Call ended"))
                        case .unknown: EmptyView()
                        }
                    }
                }
                Spacer(minLength: Theme.Space.sm)
                if model.calls.isOnCall(link.room) {
                    Button("Open") { router.callShown = true }
                        .buttonStyle(.peel(.outline, size: .touch))
                        .fixedSize()
                } else {
                    Button("Join") {
                        PendingCall.join(link, chat: chat).ask(model, router, pending: $pending)
                    }
                    .buttonStyle(.peel(.outline, size: .touch))
                    .disabled(model.calls.joiningRoom != nil)
                    .fixedSize()
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
        }
        .callSwitchConfirmation($pending, model: model, router: router)
        // Only while the row is drawn, and only for a recent call.
        .task(id: link.room) {
            guard CallLink.mayBeLive(message) else { return }
            await model.calls.watch(link, in: chat)
        }
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .phoneFont(.secondary)
            .foregroundStyle(Theme.secondaryText)
    }

    private func who(_ people: [CallParticipant], _ text: String) -> some View {
        HStack(spacing: 7) {
            CallPeopleStack(people: people, size: Theme.AvatarSize.md, border: Theme.quote)
            OnlineDot()
            Text(text)
                .phoneFont(.secondary)
                .monospacedDigit()
                .foregroundStyle(Theme.text)
        }
    }
}

// MARK: - Payments and requests

/// Sats sent in a direct message: the bolt in the photo's place, "You sent
/// 1,000 sats" as the header, the note, and for yours the wait or Retry.
struct PaymentRowView: View {
    let row: ChatRow
    let composer: ComposerID
    var flashed = false

    private var message: Message { row.message }

    var body: some View {
        RowFrame(row: row, flashed: flashed) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 13))
                .foregroundStyle(message.deleted ? Theme.secondaryText : Theme.attention)
                .frame(width: 28, height: 28)
                .background(Theme.attention.opacity(message.deleted ? 0.06 : 0.14), in: Circle())
        } content: {
            RunHeaderLine(row: row, headline: headline)
            if !message.deleted, let note = message.content?.trimmed.nilIfEmpty {
                MessageText(text: note, chat: message.chat, size: PhoneFont.message.size)
            }
            if message.fromMe, !message.deleted {
                switch message.delivery {
                case .pending: WaitingLine(since: message.date, what: String(localized: "Payment"), person: message.chat)
                case .unsettled: QuietLine(text: String(localized: "Payment not settled"))
                case .failed: UndeliveredLine(message: message)
                case .delivered, nil: EmptyView()
                }
            } else if !message.deleted, message.arrived == false {
                QuietLine(text: String(localized: "Not received"))
            }
        }
        .opacity(message.isSending() ? 0.6 : 1)
        .messageActions(MessageActions(row: row, composer: composer, model: nil))
    }

    private var who: String { row.sender.name }

    private var headline: Text {
        if message.deleted {
            return Text("This payment has been deleted").italic().foregroundColor(Theme.secondaryText)
        } else if let msat = message.amountMsat, msat > 0 {
            let amount = Text(Sats.format(msat: msat)).fontWeight(.semibold)
            return (message.fromMe ? Text("You sent \(amount)") : Text("\(who) sent you \(amount)"))
                .foregroundColor(Theme.text)
        } else {
            return (message.fromMe ? Text("You sent a payment") : Text("\(who) sent a payment with no sats"))
                .foregroundColor(Theme.secondaryText)
        }
    }
}

/// A request to be paid: who asked, how much (the invoice's, never the
/// message's words), its memo and whether it is paid. Paying it comes with
/// the phone's payment flows (F2c); the Mac pays it today.
struct RequestRowView: View {
    let row: ChatRow
    let composer: ComposerID
    var flashed = false

    var body: some View {
        let message = row.message
        let invoice = row.paymentRequest?.invoice
        RowFrame(row: row, flashed: flashed) {
            Avatar(name: row.sender.avatarName, url: row.sender.photoURL, size: RowMetrics.avatar, hue: row.sender.hue)
        } content: {
            RunHeaderLine(row: row)
            PhoneCard {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt").accessibilityHidden(true)
                        Text("\(row.sender.label) requested")
                        Spacer(minLength: Theme.Space.sm)
                        if case .paid = row.paymentRequest?.state {
                            Label("Paid", systemImage: "checkmark")
                                .phoneFont(PhoneFont.secondary.weight(.semibold))
                                .foregroundStyle(Theme.text)
                        }
                    }
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.secondaryText)
                    if let invoice {
                        Text(Sats.format(msat: invoice.amountMsat))
                            .phoneFont(.title)
                            .monospacedDigit()
                            .foregroundStyle(Theme.text)
                        if !invoice.memo.isEmpty {
                            Text(invoice.memo).phoneFont(.message).foregroundStyle(Theme.text)
                        }
                        if !message.fromMe, row.paymentRequest?.paysRequester == false {
                            Text("This invoice pays \(Formatting.shortKey(invoice.payee)), not \(row.sender.name).")
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.attention)
                        }
                        Text(status(invoice))
                            .phoneFont(.secondary)
                            .monospacedDigit()
                            .foregroundStyle(Theme.secondaryText)
                    } else {
                        Text("Can't read this invoice, so it can't be paid.")
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, Theme.Space.md)
                .frame(maxWidth: 320, alignment: .leading)
            }
            if message.fromMe, message.delivery == .failed { UndeliveredLine(message: message) }
        }
        .messageActions(MessageActions(row: row, composer: composer, model: nil))
    }

    /// Where it stands, as the Mac's footer words it (paying it waits for F2c).
    private func status(_ invoice: Invoice) -> String {
        switch row.paymentRequest?.state ?? .open {
        case .underpaid: return String(localized: "Partly paid. This invoice can't take the rest.")
        case .paid(let at):
            guard let at else { return row.message.fromMe ? String(localized: "Paid") : String(localized: "You paid") }
            let when = Formatting.when(at)
            return row.message.fromMe ? String(localized: "Paid · \(when)") : String(localized: "You paid · \(when)")
        case .paying: return String(localized: "Paying…")
        case .open, .failed:
            if invoice.isExpired() { return String(localized: "Expired at \(invoice.expiresAt.map(Formatting.expiry) ?? "")") }
            if row.message.fromMe { return String(localized: "Waiting to be paid · expires \(invoice.expiresAt.map(Formatting.expiry) ?? String(localized: "never"))") }
            return String(localized: "Pay it from the Mac for now")
        }
    }
}

// MARK: - Under a message

/// The boosts as a chip (the orange bolt and the total, on `quote`, yours
/// on `boostMineFill`), then your boosts still on their way or failed.
struct BoostLineView: View {
    let boosts: BoostSummary
    let chat: String
    let inTribe: Bool
    var showsChip = true

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if showsChip, boosts.count > 0 { BoostChipView(boosts: boosts, chat: chat, inTribe: inTribe) }
            if let since = boosts.pendingSince {
                WaitingLine(since: since, what: String(localized: "Boost"), person: inTribe ? nil : chat)
            }
            ForEach(Array(boosts.unsettled.enumerated()), id: \.offset) { _, boost in
                QuietLine(text: String(localized: "Boost of \(Sats.format(msat: boost.amountMsat)) not settled"))
            }
            ForEach(boosts.failed, id: \.id) { boost in
                UndeliveredLine(message: boost)
            }
        }
    }
}

private struct BoostChipView: View {
    @Environment(AppModel.self) private var model
    let boosts: BoostSummary
    let chat: String
    let inTribe: Bool

    @State private var showing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let shownBoosters = 3
    private static let overlap: CGFloat = 5

    /// One per person, first boost first, by alias as the Mac app keeps
    /// them; a boost without an alias counts on its own.
    private var boosters: [BoostSummary.Boost] {
        var seen = Set<String>()
        return boosts.boosts.enumerated().filter { index, boost in
            seen.insert(boost.fromMe ? "\u{0}me" : boost.alias.map { "a\($0)" } ?? "#\(index)").inserted
        }.map(\.element)
    }

    var body: some View {
        let people = boosters
        let pending = boosts.pendingSince != nil
        let mine = boosts.boostedByMe && !pending
        Chip(.inset, lit: mine, action: { showing = true }) {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.attention.opacity(pending ? 0.5 : 1))
                    .popOnce(when: mine)
                Text("\(Sats.number(msat: boosts.totalMsat)) sats")
                    .fontWeight(.semibold)
                    .foregroundStyle(mine ? Theme.boostMineText : Theme.text)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(boosts.totalMsat)))
                    .animation(.arrive(0.3), value: boosts.totalMsat)
                HStack(spacing: -Self.overlap) {
                    ForEach(Array(people.prefix(Self.shownBoosters).enumerated()), id: \.offset) { index, boost in
                        let avatar = model.avatar(fromMe: boost.fromMe, alias: boost.alias, photoURL: boost.photoURL,
                                                  chat: chat, inTribe: inTribe)
                        Avatar(name: avatar.avatarName, url: avatar.photoURL, size: Theme.AvatarSize.xs, hue: avatar.hue)
                            .padding(1)
                            .background(ChipStyle.inset.fill(lit: mine), in: Circle())
                            .zIndex(Double(Self.shownBoosters - index))
                    }
                }
                .accessibilityHidden(true)
                if people.count > Self.shownBoosters {
                    Text("+\(people.count - Self.shownBoosters)")
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .phoneFont(.time)
            .monospacedDigit()
            .padding(.leading, 8)
            .padding(.trailing, people.count > Self.shownBoosters ? 8 : 3)
            .padding(.vertical, 3)
        }
        .accessibilityLabel("Boosts, \(Sats.format(msat: boosts.totalMsat)), shows who boosted")
        .popover(isPresented: $showing) {
            BoostersList(boosts: boosts, chat: chat, inTribe: inTribe)
                .presentationCompactAdaptation(.popover)
        }
    }
}

/// Who boosted a message and by how much, oldest first (the Mac's
/// boosters panel).
private struct BoostersList: View {
    @Environment(AppModel.self) private var model
    let boosts: BoostSummary
    let chat: String
    let inTribe: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Boosts").font(Theme.font(15, .semibold)).foregroundStyle(Theme.text)
            Text("\(Sats.format(msat: boosts.totalMsat)) from \(Formatting.count(boosts.count, .boost))")
                .font(Theme.font(13))
                .monospacedDigit()
                .foregroundStyle(Theme.secondaryText)
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    ForEach(Array(boosts.boosts.enumerated()), id: \.offset) { _, boost in
                        let avatar = model.avatar(fromMe: boost.fromMe, alias: boost.alias, photoURL: boost.photoURL,
                                                  chat: chat, inTribe: inTribe)
                        HStack(spacing: Theme.Space.sm) {
                            Avatar(name: avatar.avatarName, url: avatar.photoURL, size: Theme.AvatarSize.md, hue: avatar.hue)
                            Text(avatar.label)
                                .foregroundStyle(avatar.hue.name)
                                .lineLimit(1)
                            Spacer(minLength: Theme.Space.sm)
                            if boost.pendingSince != nil || boost.unsettled {
                                Text(boost.unsettled ? String(localized: "not settled") : String(localized: "sending"))
                                    .font(Theme.font(12))
                                    .foregroundStyle(Theme.secondaryText)
                                    .fixedSize()
                            }
                            Text(Sats.format(msat: boost.amountMsat))
                                .font(Theme.font(13))
                                .monospacedDigit()
                                .foregroundStyle(Theme.secondaryText)
                                .fixedSize()
                        }
                    }
                }
            }
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Theme.Space.md)
        .frame(minWidth: 260, idealWidth: 300)
    }
}

/// Under a collapsed thread: who replied, "4 replies" in `link` blue and
/// the last reply's time. Opens the thread sheet.
struct ThreadSummaryButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.surface) private var surface
    let summary: ThreadSummary
    let inTribe: Bool

    var body: some View {
        Button {
            model.openThread(ThreadRef(chat: summary.chat, uuid: summary.uuid))
        } label: {
            VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Theme.Space.sm) {
                HStack(spacing: -5) {
                    ForEach(Array(summary.participants.prefix(3).enumerated()), id: \.offset) { _, person in
                        let avatar = model.avatar(fromMe: person.fromMe, alias: person.alias, photoURL: person.photoURL,
                                                  chat: summary.chat, inTribe: inTribe)
                        Avatar(name: avatar.avatarName, url: avatar.photoURL, size: Theme.AvatarSize.sm, hue: avatar.hue)
                            .overlay(Circle().strokeBorder(Theme.background, lineWidth: 1.5))
                    }
                }
                Text(Formatting.replies(summary.count))
                    .phoneFont(PhoneFont.secondary.weight(summary.unread > 0 ? .bold : .semibold))
                    .foregroundStyle(Theme.link)
                if summary.unread > 0 {
                    Text("\(summary.unread) new")
                        .phoneFont(PhoneFont.time.weight(.bold))
                        .foregroundStyle(Theme.text)
                }
                if let last = summary.lastDate {
                    Text(Formatting.time(last))
                        .phoneFont(.time)
                        .monospacedDigit()
                        .foregroundStyle(Theme.quietText(on: surface))
                        .lineLimit(1)
                }
            }
            if let latest = summary.latest {
                let sender = model.sender(of: latest)
                (Text(sender.label + ": ").fontWeight(.semibold).foregroundColor(sender.hue.name)
                    + Text(latest.threadReplyPreview).foregroundColor(Theme.quietText(on: surface)))
                    .phoneFont(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            }
            .frame(minHeight: Theme.touchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// "Not delivered" (or "Not uploaded", "Boost of 21 sats not sent") with
/// Retry and Discard, the Mac's `UndeliveredActions`: a payment's Retry
/// goes through `PaymentAttempt`, over the threshold first asking to tap
/// "Send 1,000 sats" again; Discard asks once, in place.
struct UndeliveredLine: View {
    @Environment(AppModel.self) private var model
    let message: Message

    @State private var confirmingDiscard = false
    @State private var attempt = PaymentAttempt()

    private var isPayment: Bool { MessageType.payments.contains(message.type) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Theme.Space.md) {
                if let armed = attempt.armed {
                    Button(message.type == MessageType.boost ? String(localized: "Boost \(Sats.format(msat: armed))") : String(localized: "Send \(Sats.format(msat: armed))")) {
                        Task { await retry() }
                    }
                    .foregroundStyle(Theme.attention)
                    Button("Cancel") { attempt.armed = nil }
                        .foregroundStyle(Theme.secondaryText)
                } else if confirmingDiscard {
                    Text("Discard, never sent?").foregroundStyle(Theme.secondaryText)
                    Button("Discard") { Task { await model.discard(message) } }
                        .foregroundStyle(Theme.text)
                    Button("Cancel") { confirmingDiscard = false }
                        .foregroundStyle(Theme.secondaryText)
                } else {
                    Text(message.undeliveredLabel).foregroundStyle(Theme.secondaryText)
                    // Ours from history or another device is never paid again from here.
                    if message.isRetryable() {
                        Button("Retry") { Task { await retry() } }
                            .foregroundStyle(Theme.link)
                            .disabled(attempt.working)
                    }
                    if message.isDiscardable {
                        Button("Discard") { confirmingDiscard = true }
                            .foregroundStyle(Theme.secondaryText)
                    }
                }
            }
            .buttonStyle(.plain)
            .phoneFont(PhoneFont.secondary.weight(.medium))
            .monospacedDigit()
            .frame(minHeight: Theme.touchTarget)
            if let problem = attempt.problem { ProblemText(problem) }
        }
    }

    private func retry() async {
        guard isPayment else { return await model.resend(message) }
        _ = await attempt.run { await model.retryPayment(message, confirmedMsat: $0) }
    }
}

/// "Message waiting for the server…" once a send that may have paid has
/// gone unconfirmed past the usual wait; for a payment to a person, waiting
/// for them to come online. No Retry: it may have paid (the Mac's
/// `WaitingForServer`).
struct WaitingLine: View {
    @Environment(AppModel.self) private var model
    let since: Date
    let what: String
    var person: String?

    var body: some View {
        TimelineView(.redrawing(at: since.addingTimeInterval(Message.confirmationTimeout))) { context in
            if context.date.timeIntervalSince(since) >= Message.confirmationTimeout {
                QuietLine(text: person.map {
                    String(localized: "\(what) waiting for \(model.contactName($0) ?? String(localized: "them")) to come online · can't be cancelled")
                } ?? String(localized: "\(what) waiting for the server…"))
            }
        }
    }
}

/// A short state under a row, in the quiet grey.
struct QuietLine: View {
    let text: String

    var body: some View {
        Text(text)
            .phoneFont(PhoneFont.time.weight(.medium))
            .foregroundStyle(Theme.secondaryText)
    }
}

// MARK: - Between rows

/// "Name wants to join", in a private tribe's chat: the owner's answer, or
/// Decline and Approve for the owner to give one (as the Mac app shows it).
struct JoinRequestRow: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let sender: Sender
    /// Whether the owner approved, once answered.
    let approved: Bool?
    /// The answer on its way, as `sent`: true to approve. Each answer costs
    /// the tribe's price, so it goes once. One the model already knows of
    /// (`AppModel.joinAnswers`: Peel approving Jamie by itself, or one sent
    /// before the row was drawn again) shows the same, with no buttons.
    @State private var sending: Bool?
    @State private var sent: Bool?

    var body: some View {
        VStack(spacing: 6) {
            if let approved {
                RowNote(text: approved ? String(localized: "\(sender.name) wants to join · Approved") : String(localized: "\(sender.name) wants to join · Declined"))
            } else {
                RowNote(text: String(localized: "\(sender.name) wants to join"))
                if model.tribes[message.chat]?.canManage == true { buttons }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if let sent = message.uuid.flatMap({ model.joinAnswers[$0] }) ?? sent {
            Text(sent ? String(localized: "Approving…") : String(localized: "Declining…"))
                .phoneFont(.secondary)
                .foregroundStyle(Theme.secondaryText)
        } else if sending != nil {
            ProgressView()
        } else {
            HStack(spacing: Theme.Space.sm) {
                Button("Decline") { run(false) }
                    .buttonStyle(.peel(.ghost, size: .touch))
                Button("Approve") { run(true) }
                    .buttonStyle(.peel(.primary, size: .touch))
            }
        }
    }

    private func run(_ approve: Bool) {
        sending = approve
        Task {
            if await model.answerJoinRequest(message, approve: approve) { sent = approve }
            sending = nil
        }
    }
}

/// A tribe's note ("Ann joined"), a request to join, or a missing original.
struct RowNote: View {
    let text: String
    var italic = false

    var body: some View {
        Text(text)
            .phoneFont(.secondary)
            .italic(italic)
            .foregroundStyle(Theme.secondaryText)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.phoneGutter)
            .padding(.vertical, 6)
    }
}

/// The tools an agent's reply ran, above it in its DM: one quiet line
/// each, in line with the messages' text ("Read unseen messages · Kate").
struct AgentToolLines: View {
    let tools: [AgentToolLine]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // By position: a reply may run one tool twice.
            ForEach(Array(tools.enumerated()), id: \.offset) { _, tool in
                let asked = AgentToolTitle.asked(tool.summary, tool: tool.name)
                HStack(spacing: 6) {
                    Text(AgentToolTitle.of(tool.name))
                        .layoutPriority(1)
                    if !asked.isEmpty {
                        Text("· " + asked)
                            .truncationMode(.tail)
                    }
                    if tool.failed {
                        Text("· failed")
                            .fixedSize()
                    }
                }
                .lineLimit(1)
                .accessibilityElement(children: .combine)
            }
        }
        .agentLine()
    }
}

/// What an agent's reply points to, one quiet line each as on the Mac: its
/// label and title, and where it opens. One on a box linked here opens on
/// that box's own strut in a sheet (`Boxes.page(showing:title:)`,
/// `OrgPageSheet`), one in the agent's DM from a linked server's Jamie on
/// that server's (`Boxes.page(on:showing:title:)`, docs/box-agent-peer.md),
/// else its https link in the system's browser; with neither, the line says
/// why (one on the Mac's own strut, which only the Mac reaches). In a tribe
/// (`inTribe`, Jamie's deliverables, docs/jamie-tribes.md) the same, but
/// anyone could have sent it: one on a box opens only at a linked box's
/// own address, and an app asks first.
struct AgentArtifactLines: View {
    let artifacts: [AgentArtifact]
    var inTribe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // By position: a reply may name one thing twice.
            ForEach(Array(artifacts.enumerated()), id: \.offset) { _, artifact in
                AgentArtifactLine(artifact: artifact, inTribe: inTribe)
            }
        }
        .agentLine()
    }
}

struct AgentArtifactLine: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    /// Set on the Talk call's screen (`TalkView`): a full-screen cover, over
    /// the root's sheet, so a page or link opens in a sheet of its own there.
    @Environment(TalkOpener.self) private var talkOpener: TalkOpener?
    @Environment(\.openURL) private var openURL
    let artifact: AgentArtifact
    let inTribe: Bool

    /// An app sent in a tribe, asking before it opens.
    @State private var asking = false

    var body: some View {
        let server = server
        let whereTo = whereTo(server)
        if let open = open(server) {
            Button(action: asksFirst ? { asking = true } : open) { line(where: whereTo, opens: true) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens it")
                .confirmationDialog(artifact.tribeAppQuestion(on: whereTo ?? ""), isPresented: $asking,
                                    titleVisibility: .visible) {
                    Button("Open app", action: open)
                    Button("Cancel", role: .cancel) {}
                }
        } else {
            line(where: whereTo, opens: false)
        }
    }

    /// Whether it opens on its box as an app sent in a tribe: asked first.
    private var asksFirst: Bool {
        guard artifact.asksBeforeOpening(inTribe: inTribe), let handle = artifact.handle else { return false }
        if handle.box != nil { return linkedBox != nil }
        return false
    }

    /// The box linked here that its post named, for one on a box; nil for
    /// any other (which never reads the boxes, so never redraws with them).
    private var linkedBox: BoxLink? {
        guard let handle = artifact.handle, handle.box != nil else { return nil }
        return handle.link(in: model.boxes.links)
    }

    /// The linked server a deliverable from the agent's DM is on, its first
    /// hop naming it (docs/box-agent-peer.md); nil in a tribe, where anyone
    /// could have named it.
    private var server: BoxLink? {
        guard !inTribe, let handle = artifact.handle else { return nil }
        return model.server(of: handle)
    }

    /// A page shown where this line's taps go: the Talk screen's own sheet, else the root's.
    private func show(_ page: OrgPageRequest) {
        if let talkOpener { talkOpener.opened = .page(page) } else { router.orgPage = page }
    }

    private func line(where place: String?, opens: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "doc.text")
                .font(.system(size: 11))
                .accessibilityHidden(true)
            Text(artifact.label.map { "\($0): \(artifact.title)" } ?? artifact.title)
                .foregroundStyle(Theme.text)
                .layoutPriority(1)
            if let place {
                Text("· " + place)
                    .truncationMode(.tail)
            }
            if opens {
                Text("Open")
                    .foregroundStyle(Theme.link)
                    .fixedSize()
            }
        }
        .lineLimit(1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// How it opens here, if it does: on its linked box or its linked `server`,
    /// else its link. Made again on the tap: the tokens may have been renewed since.
    private func open(_ server: BoxLink?) -> (() -> Void)? {
        if let handle = artifact.handle, linkedBox != nil {
            // As the box's member, the token checked on the tap as Open checks it.
            return { Task { if let page = await model.boxes.page(showing: handle, title: artifact.title) { show(page) } } }
        }
        if let handle = artifact.handle, let server {
            // As the server's member, the token checked on the tap as Open checks it.
            return { Task { if let page = await model.boxes.page(on: server, showing: handle, title: artifact.title) { show(page) } } }
        }
        return artifact.url.map { url in { if let talkOpener { talkOpener.opened = .link(url) } else { openURL(url) } } }
    }

    /// Where it is: the box or `server`, the link's host, or why it does not open here.
    private func whereTo(_ server: BoxLink?) -> String? {
        guard let handle = artifact.handle else { return artifact.url?.host() }
        if handle.box != nil { return linkedBox?.title ?? artifact.url?.host() ?? handle.notLinked }
        if let server { return server.title }
        if let host = artifact.url?.host() { return host }
        return handle.peer == nil ? String(localized: "On your Mac") : nil
    }
}

/// A request from the agent to the Mac, one quiet line like a tool's:
/// "Read your unread messages ✓", "Send a message · Waiting for your
/// approval on your Mac"; reads back to back as the Mac folds them,
/// "Checked unread messages and 4 chats ✓". The phone never answers one
/// (decision 9).
struct AgentRequestLine: View {
    let label: String
    /// How it stands; nil when all of it is done.
    let request: AgentRequest?

    var body: some View {
        // One text, so a long outcome wraps under the words, not beside them;
        // unanswered, it turns too late at its expiry.
        TimelineView(.redrawing(at: request?.changesAt)) { context in
            if let outcome = request?.outcomeElsewhere(at: context.date) {
                Text("\(label) · \(outcome)")
            } else {
                Text("\(label)  \(Image(systemName: "checkmark"))")
                    .accessibilityLabel("\(label), done")
            }
        }
        .agentLine()
    }
}

private extension View {
    /// A quiet line of the agent's DM, under the messages' text column.
    func agentLine() -> some View {
        phoneFont(.secondary)
            .foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, RowMetrics.textInset)
            .padding(.trailing, Theme.phoneGutter)
            .padding(.vertical, 3)
    }
}

/// "Today" as an outline badge on a hairline.
struct DayDividerLine: View {
    let date: Date

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Theme.divider.frame(height: 1)
            Text(Formatting.dayHeading(date))
                .phoneFont(PhoneFont.time.weight(.semibold))
                .foregroundStyle(Theme.secondaryText)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .overlay(Capsule().strokeBorder(Theme.divider))
                .fixedSize()
            Theme.divider.frame(height: 1)
        }
        .padding(.horizontal, Theme.phoneGutter)
        .padding(.vertical, Theme.Space.sm)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The Mac's blue "New messages" line: blue, because blue is unread.
struct NewMessagesLine: View {
    var body: some View {
        HStack(spacing: 10) {
            Theme.accent.frame(height: 1)
            Text("New messages")
                .phoneFont(PhoneFont.time.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .fixedSize()
        }
        .padding(.horizontal, Theme.phoneGutter)
        .padding(.vertical, 6)
    }
}

/// "4 replies" on a hairline, between a thread's original and its replies.
struct RepliesLine: View {
    let count: Int

    var body: some View {
        HStack(spacing: 10) {
            Text(count == 0 ? String(localized: "No replies yet") : Formatting.replies(count))
                .phoneFont(.time)
                .foregroundStyle(Theme.tertiaryText)
                .fixedSize()
            Theme.divider.frame(height: 1)
        }
        .padding(.horizontal, Theme.phoneGutter)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
