import SwiftUI
import PeelCore
import PeelUI

// MARK: - In the conversation

/// Under a message: its boosts as a quiet chip ("⚡ 1,210 sats" and the
/// boosters' photos; tinted when you boosted it), who boosted in a card on hover, and your boosts that are still on
/// their way or failed.
struct BoostLine: View {
    let boosts: BoostSummary
    /// The boosted message's chat, which keys the boosters' colours.
    let chat: String
    let inTribe: Bool
    /// Tells this message's hover card from every other's: its message id.
    let source: AnyHashable
    /// False under a deleted message: only our failed boosts stay, to clear.
    var showsChip = true

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if showsChip, boosts.count > 0 {
                BoostChip(boosts: boosts, chat: chat, inTribe: inTribe, source: source)
            }
            if let since = boosts.pendingSince {
                WaitingForServer(since: since, what: String(localized: "Boost"), person: inTribe ? nil : chat)
            }
            ForEach(Array(boosts.unsettled.enumerated()), id: \.offset) { _, boost in
                NotSettled(what: String(localized: "Boost of \(Sats.format(msat: boost.amountMsat))"))
            }
            ForEach(boosts.failed, id: \.id) { boost in
                UndeliveredActions(message: boost)
            }
        }
    }
}

/// As the Mac app draws it (`NewMessageBoostView`): a bolt, the total
/// ("1,210 sats"), then the first three boosters' photos overlapping, one
/// per person in the order they boosted, and "+N" for the other people.
/// Quiet, as Slack's reactions are (Tom, 2026-10-08: it shouted louder than
/// the message): small, on a soft fill inside a hairline, with Sphinx's
/// orange bolt (faded while your boost waits for the server). One of
/// yours, once the server has it, tints it faintly and puts its total in
/// `boostMineText`.
private struct BoostChip: View {
    @Environment(AppModel.self) private var model
    let boosts: BoostSummary
    let chat: String
    let inTribe: Bool
    /// Keys the hover card, so two chips never share one.
    let source: AnyHashable
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let shownBoosters = 3
    /// A booster without a photo shows their initial on their colour, as
    /// everywhere else.
    private static let avatarSize = Theme.AvatarSize.xs
    private static let overlap: CGFloat = 5

    /// One per person, first boost first: by alias, as the Mac app keeps
    /// them (a boost is all a person is known by here); one without an
    /// alias counts on its own.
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
        Chip(.inset, lit: mine) {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.attention.opacity(pending ? 0.5 : 1))
                    .popOnce(when: mine)
                Text(String(localized: "\(Sats.number(msat: boosts.totalMsat)) sats")).font(Theme.font(11, .semibold))
                    .foregroundColor(mine ? Theme.boostMineText : Theme.text)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(boosts.totalMsat)))
                    .animation(.arrive(0.3), value: boosts.totalMsat)
                HStack(spacing: -Self.overlap) {
                    ForEach(Array(people.prefix(Self.shownBoosters).enumerated()), id: \.offset) { index, boost in
                        let avatar = model.avatar(fromMe: boost.fromMe, alias: boost.alias, photoURL: boost.photoURL,
                                                  chat: chat, inTribe: inTribe)
                        Avatar(name: avatar.avatarName, url: avatar.photoURL, size: Self.avatarSize, hue: avatar.hue)
                            .padding(1)
                            .background(ChipStyle.inset.fill(lit: mine), in: Circle())
                            .zIndex(Double(Self.shownBoosters - index))
                    }
                }
                // The letters name no one; the hover card does.
                .accessibilityHidden(true)
                if people.count > Self.shownBoosters {
                    Text("+\(people.count - Self.shownBoosters)")
                        .font(Theme.font(11, .medium))
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .monospacedDigit()
            .padding(.leading, 7)
            .padding(.trailing, people.count > Self.shownBoosters ? 7 : 2)
            .padding(.vertical, 1)
        }
        .accessibilityLabel(boosts.boostedByMe ? String(localized: "\(boosts.summaryLine), yours among them") : boosts.summaryLine)
        .peelHoverCard(source) {
            BoostersPanel(boosts: boosts, chat: chat, inTribe: inTribe)
        }
    }
}

private extension BoostSummary {
    /// "1,210 sats from 3 boosts".
    var summaryLine: String {
        "\(Sats.format(msat: totalMsat)) from \(Formatting.count(count, .boost))"
    }
}

/// Who boosted a message and by how much, oldest first. The body of the
/// boost chip's hover card, which brings its own box.
private struct BoostersPanel: View {
    @Environment(AppModel.self) private var model
    let boosts: BoostSummary
    let chat: String
    let inTribe: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Boosts")
                .font(Theme.font(15, .bold))
            Text(boosts.summaryLine)
                .monospacedDigit()
                .muted()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(boosts.boosts.enumerated()), id: \.offset) { _, boost in
                        let avatar = model.avatar(fromMe: boost.fromMe, alias: boost.alias, photoURL: boost.photoURL,
                                                  chat: chat, inTribe: inTribe)
                        ListRow {
                            Avatar(name: avatar.avatarName, url: avatar.photoURL, size: Theme.AvatarSize.md, hue: avatar.hue)
                        } title: {
                            Text(avatar.label)
                                .foregroundStyle(avatar.hue.name)
                                .lineLimit(1)
                        } trailing: {
                            HStack(spacing: Theme.Space.sm) {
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
            }
            // The rows' own inset lines their text up with the card's.
            .padding(.horizontal, -8)
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 320)
    }
}

/// "Waiting for the server…" once our payment or boost, or a message that
/// paid a tribe's price, has gone unconfirmed past the usual wait; for a
/// payment to a person (`person`, a direct message's chat)
/// "Waiting for Bob to come online", since their server holds the sats
/// until their app answers. It may have paid, so there is no Discard or
/// Retry until the engine marks it failed; Peel has no way to cancel it
/// and the server no expiry for it, so it says so (payments review F5).
struct WaitingForServer: View {
    @Environment(AppModel.self) private var model
    let since: Date
    let what: String
    var person: String?

    var body: some View {
        TimelineView(.redrawing(at: since.addingTimeInterval(Message.confirmationTimeout))) { context in
            if context.date.timeIntervalSince(since) >= Message.confirmationTimeout {
                let words = person.map { person in
                    let name = model.contactName(person)
                    return (label: String(localized: "\(what) waiting for \(name ?? String(localized: "them")) to come online · can't be cancelled"),
                            help: name.map { String(localized: "It pays when \($0) next opens Sphinx.") } ?? String(localized: "It pays when they next open Sphinx."))
                } ?? (label: String(localized: "\(what) waiting for the server…"),
                      help: String(localized: "It may have paid already, so it can't be resent."))
                Text(words.label)
                    .font(Theme.font(11, .medium))
                    .foregroundStyle(Theme.secondaryText)
                    .help(words.help)
            }
        }
    }
}

/// Our payment or boost the server passed on but never settled
/// (`Message.Delivery.unsettled`): they have the message, the sats may not
/// have moved. No Retry: it may still have paid.
struct NotSettled: View {
    let what: String

    /// The same words in Payments' detail.
    static let explanation = PaymentItem.notSettled

    var body: some View {
        Text("\(what) not settled")
            .font(Theme.font(11, .medium))
            .foregroundStyle(Theme.secondaryText)
            .help(Self.explanation + ".")
    }
}

/// A direct payment in the timeline: a bolt, who sent how much ("You sent
/// 1,000 sats", "Bob sent you 1,000 sats"), the note, the time, and for
/// ours the delivery bolt, the wait or Retry.
struct PaymentRow: View {
    let row: ChatRow
    /// Lit for a moment, just jumped to.
    var flashed = false

    @State private var hovering = false

    /// The bolt badge's diameter; a single-line payment centres against it.
    private static let badgeSize: CGFloat = 28

    /// The square a payment's picture is drawn in.
    static let templateSide: CGFloat = 140

    private var message: Message { row.message }

    var body: some View {
        HStack(alignment: .top, spacing: MessageRow.gutterSpacing) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 13))
                .foregroundStyle(message.deleted ? Theme.secondaryText : Theme.attention)
                .frame(width: Self.badgeSize, height: Self.badgeSize)
                .background(Theme.attention.opacity(message.deleted ? 0.06 : 0.14), in: Circle())
                .frame(width: MessageRow.avatarSize)
            VStack(alignment: .leading, spacing: 3) {
                RunHeader(row: row, headline: headline)
                if message.paymentTemplateMUID != nil {
                    // Its square is kept from the start, so the row never moves as it loads.
                    TemplateImage(message: message, side: Self.templateSide)
                        .background(Theme.quote, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        .padding(.vertical, 2)
                }
                if !message.deleted, let note = message.content?.trimmed.nilIfEmpty {
                    MessageText(text: note, chat: message.chat, loadsPreviews: row.loadsLinkPreviews)
                }
                if message.fromMe, !message.deleted {
                    switch message.delivery {
                    case .pending: WaitingForServer(since: message.date, what: String(localized: "Payment"), person: message.chat)
                    case .unsettled: NotSettled(what: String(localized: "Payment"))
                    case .failed: UndeliveredActions(message: message)
                    case .delivered, nil: EmptyView()
                    }
                } else if !message.deleted, message.arrived == false {
                    Text("Not received")
                        .font(Theme.font(11, .medium))
                        .foregroundStyle(Theme.secondaryText)
                        .help("The message came, but the sats did not.")
                }
            }
            .frame(maxWidth: MessageRow.textWidth, minHeight: Self.badgeSize, alignment: .leading)
            .opacity(message.isSending() ? 0.6 : 1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, 6)
        .rowChrome(row, lit: flashed, hovering: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .peelMenu(source: row.id) {
            message.content?.trimmed.nilIfEmpty.map { [.copyText($0)] } ?? []
        }
    }

    /// In the run header, in place of the sender's name.
    private var headline: Text {
        let who = row.sender.name
        if message.deleted {
            return Text("This payment has been deleted")
                .font(Theme.font(13))
                .italic()
                .foregroundStyle(Theme.secondaryText)
        } else if let msat = message.amountMsat, msat > 0 {
            let amount = Sats.format(msat: msat)
            return Text(message.fromMe ? String(localized: "You sent \(amount)") : String(localized: "\(who) sent you \(amount)"))
                .font(Theme.font(14))
                .monospacedDigit()
                .foregroundStyle(Theme.text)
        } else {
            // A contact's type 5 that carried no sats: whatever it declared
            // is not money received.
            return Text(message.fromMe ? String(localized: "You sent a payment") : String(localized: "\(who) sent a payment with no sats"))
                .font(Theme.font(14))
                .foregroundStyle(Theme.secondaryText)
        }
    }
}

// MARK: - Requests in a chat

/// A payment request in a direct message: who asked, how much, what for,
/// and for someone else's a Pay button; then Paid. The amount, memo and
/// payee are the invoice's, never the message's own words.
struct PaymentRequestRow: View {
    @Environment(AppModel.self) private var model
    let row: ChatRow
    /// Lit for a moment, just jumped to.
    var flashed = false

    @State private var attempt = PaymentAttempt()
    @State private var hovering = false

    private var message: Message { row.message }

    var body: some View {
        HStack(alignment: .top, spacing: MessageRow.gutterSpacing) {
            Avatar(name: row.sender.avatarName, url: row.sender.photoURL, size: MessageRow.avatarSize,
                   hue: row.sender.hue)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                RunHeader(row: row)
                card
                if message.fromMe, message.delivery == .failed {
                    UndeliveredActions(message: message)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, 6)
        .rowChrome(row, lit: flashed, hovering: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var request: PaymentRequest? { row.paymentRequest }

    @ViewBuilder private var card: some View {
        let invoice = request?.invoice
        Card(.inset) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt")
                        .font(.system(size: 11))
                    Text("\(row.sender.label) requested")
                    Spacer(minLength: 8)
                    if case .paid = request?.state {
                        Label("Paid", systemImage: "checkmark")
                            .font(Theme.font(12, .semibold))
                            .foregroundStyle(Theme.text)
                    }
                }
                .muted()
                if let invoice {
                    BigAmount(amount: Sats.number(msat: invoice.amountMsat), size: 22, unitSize: 14, spacing: 5)
                    if !invoice.memo.isEmpty {
                        Text(invoice.memo).font(Theme.font(14)).fixedSize(horizontal: false, vertical: true)
                    }
                    if !message.fromMe, request?.paysRequester == false {
                        Text("This invoice pays \(Formatting.shortKey(invoice.payee)), not \(row.sender.name).")
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.attention)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    footer(invoice)
                } else {
                    Text("Can't read this invoice, so it can't be paid.")
                        .font(Theme.font(13))
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, Theme.Space.md)
            .frame(width: 320, alignment: .leading)
        }
        .padding(.top, 2)
    }

    @ViewBuilder private func footer(_ invoice: Invoice) -> some View {
        switch request?.state ?? .open {
        case .underpaid(let msat):
            let shown = msat.map { Sats.format(msat: $0, of: invoice.amountMsat) } ?? String(localized: "an unknown amount")
            Text(String(localized: "Partly paid: \(shown). This invoice can't take the rest."))
                .font(Theme.font(12))
                .monospacedDigit()
                .foregroundStyle(Theme.attention)
                .fixedSize(horizontal: false, vertical: true)
        case .paid(let at):
            Text(message.fromMe
                 ? (at.map { String(localized: "Paid · \(Formatting.when($0))") } ?? String(localized: "Paid"))
                 : (at.map { String(localized: "You paid · \(Formatting.when($0))") } ?? String(localized: "You paid")))
                .monospacedDigit()
                .muted()
        case .paying:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Paying…")
            }
            .muted()
        case .open, .failed:
            UntilExpiry(invoice: invoice) { expired in
                if expired {
                    Text("Expired at \(invoice.expiresAt.map(Formatting.expiry) ?? "")")
                        .monospacedDigit()
                        .muted()
                } else if message.fromMe {
                    Text("Waiting to be paid · expires \(invoice.expiresAt.map(Formatting.expiry) ?? String(localized: "never"))")
                        .monospacedDigit()
                        .muted()
                } else {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        if case .failed(let reason) = request?.state {
                            Text(PaymentFailure(reason).words)
                                .muted()
                        }
                        PayButton(verb: String(localized: "Pay"), totalMsat: invoice.amountMsat, attempt: attempt, send: { confirmed in
                            await model.payRequest(message, invoice: invoice, confirmedMsat: confirmed)
                        }, sent: {}, isDefault: false, namesAmount: false)
                        if let problem = attempt.problem { ProblemText(problem) }
                    }
                    .padding(.top, Theme.Space.xs)
                }
            }
        }
    }
}
