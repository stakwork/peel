import SwiftUI
import PeelCore
import PeelUI

// MARK: - Rows

private extension AppModel {
    /// The counterpart's colour, or the text colour when nobody is known.
    func nameColour(of payment: PaymentItem) -> Color {
        payment.counterpart == nil ? Theme.text : hue(of: payment).name
    }
}

/// Dashed circle with a bolt: for a payment with no known person, or a daily message-fee summary.
private struct BoltRingAvatar: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "bolt")
            .font(.system(size: size * 0.45))
            .foregroundStyle(Theme.secondaryText)
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(Theme.secondaryText.opacity(0.6), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2])))
    }
}

/// Who a payment was with: their photo, or for nobody known a dashed ring with a bolt.
private struct PaymentAvatar: View {
    @Environment(AppModel.self) private var model
    let item: PaymentItem
    let size: CGFloat

    var body: some View {
        if let name = item.counterpart {
            Avatar(name: name, url: item.counterpartPhotoURL, size: size, hue: model.hue(of: item))
        } else {
            BoltRingAvatar(size: size)
        }
    }
}

struct PaymentListRow: View {
    @Environment(AppModel.self) private var model
    let item: PaymentItem
    let section: PaymentSection
    let selected: Bool
    /// Just received, shown for the first time.
    var lit = false
    let action: () -> Void

    var body: some View {
        ListRow(size: .md, selected: selected, tint: lit ? Theme.confirmed.opacity(0.14) : nil, action: action) {
            PaymentAvatar(item: item, size: Theme.AvatarSize.lg)
        } title: {
            Text(item.title)
                .font(Theme.font(14, .semibold))
                .foregroundStyle(model.nameColour(of: item))
                .lineLimit(1)
        } detail: {
            Text(item.subtitle)
                .font(Theme.font(12))
                .lineLimit(1)
        } trailing: {
            VStack(alignment: .trailing, spacing: 2) {
                SignedAmount(msat: item.amountMsat, incoming: item.incoming, status: item.status)
                    .fixedSize()
                Text(time)
                    .font(Theme.font(12))
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }

    private var time: String {
        item.timeWithStatus(Formatting.paymentTime(item.date, in: section))
    }
}

/// One calendar day's summarized 3-sat message fees, showing net inflow or outflow.
struct MessageFeesListRow: View {
    let summary: DailyMessageFees
    let section: PaymentSection
    let selected: Bool
    var lit = false
    let action: () -> Void

    var body: some View {
        ListRow(size: .md, selected: selected, tint: lit ? Theme.confirmed.opacity(0.14) : nil, action: action) {
            BoltRingAvatar(size: Theme.AvatarSize.lg)
        } title: {
            Text(summary.title)
                .font(Theme.font(14, .semibold))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
        } detail: {
            Text(summary.subtitle)
                .font(Theme.font(12))
                .lineLimit(1)
        } trailing: {
            VStack(alignment: .trailing, spacing: 2) {
                SignedAmount(msat: summary.netMagnitudeMsat, incoming: summary.isNetInflow)
                    .fixedSize()
                Text(Formatting.paymentTime(summary.date, in: section))
                    .font(Theme.font(12))
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }
}

// MARK: - A day's message fees detail

struct MessageFeesDetailPane: View {
    let summary: DailyMessageFees
    let openPayment: (PaymentItem.ID) -> Void
    let close: () -> Void

    var body: some View {
        PaneFrame(title: summary.title, close: close) {
            VStack(alignment: .leading, spacing: 6) {
                Text(summary.headline)
                    .muted()
                BigAmount(
                    amount: Sats.signed(msat: summary.netMagnitudeMsat, incoming: summary.isNetInflow),
                    color: summary.isNetInflow ? Theme.confirmed : Theme.text
                )
            }
            FactList {
                Fact(String(localized: "Day"), text: Formatting.dayHeading(summary.day))
                Fact(String(localized: "Messages"), text: "\(summary.count)")
                if summary.incomingMsat > 0 && summary.outgoingMsat > 0 {
                    Fact(String(localized: "Received"), text: Sats.format(msat: summary.incomingMsat))
                    Fact(String(localized: "Sent"), text: Sats.format(msat: summary.outgoingMsat))
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                let section = PaymentSection(summary.day)
                ForEach(summary.items) { item in
                    PaymentListRow(item: item, section: section, selected: false) {
                        openPayment(item.id)
                    }
                }
            }
        }
    }
}

// MARK: - A payment's detail

struct PaymentDetailPane: View {
    @Environment(AppModel.self) private var model
    let item: PaymentItem
    let close: () -> Void

    var body: some View {
        PaneFrame(title: String(localized: "Payment"), close: close) {
            VStack(alignment: .leading, spacing: 6) {
                Text(item.headline)
                    .muted()
                BigAmount(
                    amount: Sats.signed(msat: item.amountMsat, incoming: item.incoming),
                    color: item.status != .complete ? Theme.secondaryText : item.incoming ? Theme.confirmed : Theme.text,
                    struck: item.status == .failed
                )
            }
            who
            if let quoted = item.quoted {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text(quoted.label)
                        .muted()
                    QuotedMessage(message: quoted.message)
                }
            } else if let note = item.note {
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.kind == .invoice ? String(localized: "Memo") : String(localized: "Note"))
                        .muted()
                    Text(note)
                        .font(Theme.font(13))
                        .textSelection(.enabled)
                }
            }
            if let chat = item.chat {
                Button {
                    model.destination = .chat(chat)
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        Text(item.isTribe ? String(localized: "Open in #\(item.chatName ?? "")") : String(localized: "Open chat with \(item.chatName ?? String(localized: "them"))"))
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(.peel(.link))
            }
            facts
        }
    }

    @ViewBuilder private var who: some View {
        HStack(spacing: 10) {
            PaymentAvatar(item: item, size: Theme.AvatarSize.lg)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(Theme.font(14, .semibold))
                    .foregroundStyle(model.nameColour(of: item))
                Text(item.context)
                    .muted()
            }
            .lineLimit(1)
        }
    }

    private var facts: some View {
        FactList {
            let status = item.statusFact
            Fact(String(localized: "Status"), text: status.text, symbol: status.symbol, tint: status.settled ? Theme.confirmed : nil)
            Fact(String(localized: "When"), text: Formatting.moment(item.date, seconds: true))
            Fact(String(localized: "Amount"), text: String(localized: "\(Sats.format(msat: item.amountMsat)) · \(item.amountMsat.formatted()) msat"))
            if let fee = item.feeMsat {
                Fact(String(localized: "Routing fee"), text: fee == 0 ? String(localized: "None") : Sats.format(msat: fee))
            }
            if let why = item.keyExchangeNote {
                Fact(String(localized: "Why"), text: why)
            }
            if let ping = item.pingMsat {
                Fact(String(localized: "Ping"), text: Sats.format(msat: ping))
            }
            if let details = item.errorDetails {
                Fact(String(localized: "Details")) {
                    CopyButton(String(localized: "Copy"), text: details).buttonStyle(.peel(.outline, size: .sm))
                }
            }
            if let hash = item.paymentHash {
                Fact(String(localized: "Payment hash"), text: Formatting.shortKey(hash), monospaced: true) {
                    CopyButton(String(localized: "Copy"), text: hash).buttonStyle(.peel(.outline, size: .sm))
                }
            }
        }
    }
}

/// A message quoted in a pane: who, when, and its text.
private struct QuotedMessage: View {
    @Environment(AppModel.self) private var model
    let message: Message

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            let sender = model.sender(of: message)
            (Text(sender.label).fontWeight(.semibold).foregroundColor(sender.hue.name)
                + Text(" · \(Formatting.when(message.date))"))
                .monospacedDigit()
                .muted()
            Text(message.preview)
                .font(Theme.font(13))
                .lineSpacing(3)
                .lineLimit(6)
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.quote, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }
}
