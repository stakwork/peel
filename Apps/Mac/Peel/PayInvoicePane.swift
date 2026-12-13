import SwiftUI
import PeelCore
import PeelUI

/// Pay an invoice: paste (or drop on the window) a BOLT11, see what it asks
/// and who it pays, and pay with the shared confirmation; what stops it
/// (expired, already paid, this account's own, too little balance) shows as
/// an amber note with the button off. After paying, the status, then the fee.
struct PayInvoicePane: View {
    @Environment(AppModel.self) private var model
    @Binding var text: String
    let history: [PaymentItem]
    let show: (String) -> Void
    let receive: () -> Void
    let close: () -> Void

    @State private var attempt = PaymentAttempt()
    /// Our payment of the invoice shown, once there is one.
    @State private var payment: InvoiceRecord?
    /// What stops paying an invoice, worked out in `details`' task.
    @State private var verdict: InvoiceVerdict?

    private var invoice: Invoice? {
        text.trimmed.isEmpty ? nil : try? Invoice(text)
    }

    var body: some View {
        PaymentCard(title: String(localized: "Withdraw")) {
            let unreadable = !text.trimmed.isEmpty && invoice == nil
            FormItem(label: String(localized: "Invoice"), helper: model.payUpToText, problem: unreadable ? String(localized: "That isn't an invoice.") : nil) {
                FormTextField(label: String(localized: "Invoice"), prompt: "lnbc…", text: $text, axis: .vertical, problem: unreadable, monospaced: true)
            }
            if let invoice {
                UntilExpiry(invoice: invoice) { expired in details(invoice, expired: expired) }
            }
        }
        .task(id: invoice?.paymentHash) {
            payment = nil
            attempt.armed = nil
            attempt.problem = nil
            guard let hash = invoice?.paymentHash, let updates = model.invoiceUpdates(hash, incoming: false) else { return }
            do {
                for try await record in updates { payment = record }
            } catch {
                attempt.problem = PeelError.problem(error, couldNot: String(localized: "check the payment"))
            }
        }
    }

    /// The invoice's facts, then the outcome, what stops paying it, or Pay.
    /// Pay is off until the engine's rules are checked for what is shown
    /// now; while a recheck runs, the last note for this invoice stays.
    private func details(_ invoice: Invoice, expired: Bool) -> some View {
        // Our payment of it in the history, from here or another device.
        let sent = history.first { $0.paymentHash == invoice.paymentHash && !$0.incoming }
        let check = InvoiceCheck(invoice: invoice, expired: expired, balanceMsat: model.balanceMsat,
                                 paymentStatus: payment?.status, inHistory: sent != nil)
        let checked = verdict?.about(invoice)
        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 14) {
                BigAmount(amount: Sats.number(msat: invoice.amountMsat), size: 30)
                facts(invoice, expired: expired)
            }
            .padding(.top, Theme.Space.lg)
            .overlay(alignment: .top) { Theme.divider.frame(height: 1) }
            if let payment, payment.status != .failed {
                outcome(payment, sent: sent)
                    .animation(.arrive(0.2), value: payment.status)
            } else if let checked, checked.allowsPaying(check) {
                payForm(invoice)
            } else {
                if let checked, let problem = checked.problem {
                    blocker(problem, invoice: invoice, paidAt: checked.paidAt, sent: sent)
                }
                HStack(spacing: Theme.Space.sm) {
                    Button("Cancel", action: close).buttonStyle(.peel(.outline))
                    Spacer()
                    Button("Pay") {}
                        .buttonStyle(.peel(.primary))
                        .disabled(true)
                }
            }
        }
        .task(id: check) {
            let answer = await model.verdict(on: check)
            guard !Task.isCancelled else { return }
            verdict = answer
        }
    }

    private func payForm(_ invoice: Invoice) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let failed = payment?.error {
                Text("Last try failed (\(failed)). Nothing was sent.")
                    .muted()
            }
            FormFooter(problem: attempt.problem) {
                Button("Cancel", action: close).buttonStyle(.peel(.outline))
                PayButton(verb: String(localized: "Pay"), totalMsat: invoice.amountMsat, attempt: attempt, send: { confirmed in
                    await model.payInvoice(invoice, confirmedMsat: confirmed)
                }, sent: {}, namesAmount: false)
            }
        }
    }

    private func facts(_ invoice: Invoice, expired: Bool) -> some View {
        let key = Formatting.shortKey(invoice.payee)
        return FactList {
            Fact(String(localized: "To"), text: model.contactName(invoice.payee).map { "\($0) · \(key)" } ?? String(localized: "\(key), not a contact"))
            if !invoice.memo.isEmpty { Fact(String(localized: "Memo"), text: invoice.memo) }
            if let expires = invoice.expiresAt {
                let at = Formatting.expiry(expires)
                if expired {
                    Fact(String(localized: "Expires"), text: String(localized: "Expired at \(at)"), tint: Theme.attention)
                } else {
                    Fact(String(localized: "Expires"), text: String(localized: "\(expires.formatted(.relative(presentation: .named))), at \(at)"))
                }
            }
            if payment == nil || payment?.status == .failed {
                Fact(String(localized: "Fee"), text: String(localized: "Added on top"))
            }
        }
    }

    /// Why this invoice cannot be paid from here: the engine's own rules,
    /// in words. One amber note, and a link when there is somewhere to go.
    private func blocker(_ problem: Engine.Failure, invoice: Invoice, paidAt: Date?, sent: PaymentItem?) -> some View {
        let (title, detail) = model.invoiceBlocker(problem, invoice: invoice, paidAt: paidAt)
        var link: (String, () -> Void)?
        switch problem {
        case .invoiceAlreadyPaid:
            if let sent { link = (String(localized: "Show that payment"), { show(sent.id) }) }
        case .insufficientBalance:
            link = (String(localized: "Receive sats"), receive)
        default:
            break
        }
        return Callout(.attention, title, detail: detail) {
            if let link { Button(link.0, action: link.1).buttonStyle(.peel(.link)) }
        }
    }

    @ViewBuilder private func outcome(_ payment: InvoiceRecord, sent item: PaymentItem?) -> some View {
        switch payment.status {
        case .paid:
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Label("Paid \(Sats.format(msat: payment.amountMsat))", systemImage: "checkmark")
                    .font(Theme.font(14, .semibold))
                    .foregroundStyle(Theme.text)
                    .monospacedDigit()
                Text(item?.feeMsat.map { $0 == 0 ? String(localized: "No routing fee.") : String(localized: "Routing fee \(Sats.format(msat: $0)).") }
                     ?? String(localized: "Fee not known yet."))
                    .monospacedDigit()
                    .muted()
                HStack {
                    if let item { Button("Show the payment") { show(item.id) }.buttonStyle(.peel(.link)) }
                    Spacer()
                    Button("Done", action: close).buttonStyle(.peel(.outline))
                }
            }
            .transition(.rise(4))
        case .unsettled:
            Text(NotSettled.explanation + ".")
                .font(Theme.font(13))
                .monospacedDigit()
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        default:
            HStack(spacing: Theme.Space.sm) {
                ProgressView().controlSize(.small)
                Text("Paying \(Sats.format(msat: payment.amountMsat))…")
                    .font(Theme.font(13))
                    .monospacedDigit()
                    .foregroundStyle(Theme.secondaryText)
            }
            .transition(.opacity)
        }
    }
}
