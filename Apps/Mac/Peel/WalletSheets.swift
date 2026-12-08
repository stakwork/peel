import PeelCore
import PeelUI
import SwiftUI

/// The app wallet's CONNECT sheet (strut's specs/WALLET.md §5.2): who asks,
/// from Peel's own record of the page (the app, its version and where it
/// lives), what for, the spending limit (lowered here if the person wants,
/// never raised past what was asked), what to do over it, and when it ends.
struct WalletConnectSheetView: View {
    let sheet: WalletConnectSheet
    let done: @MainActor (WalletConnectAnswer?) -> Void

    @State private var limit: String
    @State private var overLimit: WalletConnection.OverBudget = .ask
    @State private var optional: Set<WalletMethod>
    /// Who the person signs in as, when the sheet asks.
    @State private var identity: SignInKey?

    init(sheet: WalletConnectSheet, done: @escaping @MainActor (WalletConnectAnswer?) -> Void) {
        self.sheet = sheet
        self.done = done
        _limit = State(initialValue: sheet.maxAmountMsat.map { Sats.number(msat: $0).replacingOccurrences(of: ",", with: "") } ?? "")
        _optional = State(initialValue: Set(sheet.optional))
        _overLimit = State(initialValue: sheet.held?.overBudget ?? .ask)
        _identity = State(initialValue: sheet.signIn?.keys.first)
    }

    /// The limit typed, in msat, never above what was asked; nil for none.
    private var limitMsat: Int64? {
        guard let typed = Sats.msat(limit).map(Int64.init(clamping:)) else { return nil }
        return sheet.maxAmountMsat.map { min(typed, $0) } ?? typed
    }

    private var raised: Bool {
        guard let asked = sheet.maxAmountMsat, let typed = Sats.msat(limit) else { return false }
        return typed > UInt64(asked)
    }

    var body: some View {
        let answers = WalletWords.connectAnswers(sheet)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(WalletWords.connectTitle(sheet))
                    .font(Theme.font(16, .semibold))
                Text(WalletWords.who(title: sheet.title, app: sheet.app, version: sheet.version, place: sheet.place,
                                     byOrg: sheet.byOrg))
                    .muted()
            }
            FactList(labelWidth: 120) {
                if let offer = sheet.signIn {
                    Fact(String(localized: "Sign in")) {
                        VStack(alignment: .leading, spacing: 6) {
                            // One key (the challenge names it) is no choice: only what it means.
                            if offer.keys.count > 1 {
                                Picker("Sign in", selection: $identity) {
                                    ForEach(offer.keys, id: \.self) { key in
                                        Text(WalletWords.signIn(key)).tag(Optional(key))
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.radioGroup)
                            } else if let key = offer.keys.first {
                                Text(WalletWords.signIn(key))
                            }
                            if let identity { Text(WalletWords.signInNote(identity)).muted().fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                }
                if sheet.asksWallet { walletFacts }
            }
            Text(sheet.asksWallet ? String(localized: "You can lower, raise or take this back in Account › Payments.")
                                  : String(localized: "You can take this back in Account › Payments › Connected apps."))
                .muted()
            HStack {
                Spacer()
                Button(answers.no) { done(nil) }
                    .buttonStyle(.peel(.outline))
                    .keyboardShortcut(.cancelAction)
                Button(answers.yes) {
                    done(WalletConnectAnswer(optional: Array(optional), maxAmountMsat: limitMsat, overBudget: overLimit,
                                             signIn: identity))
                }
                .buttonStyle(.peel(.primary))
                // No Return: a key meant for the page must never say yes.
                .disabled(!settled || (sheet.signIn != nil && identity == nil))
            }
        }
        .font(Theme.font(13))
        .padding(24)
        .frame(width: 460)
        .task { settled = await WalletSheetSettle.wait() }
    }

    /// What the app may spend: its methods, the limit, over it, the end.
    @ViewBuilder private var walletFacts: some View {
        Fact(String(localized: "It may")) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(WalletWords.methods(sheet.required), id: \.self) { Text($0) }
                ForEach(sheet.optional, id: \.self) { method in
                    Toggle(WalletWords.method(method), isOn: Binding(
                        get: { optional.contains(method) },
                        set: { if $0 { optional.insert(method) } else { optional.remove(method) } }
                    ))
                    .toggleStyle(.checkbox)
                }
                if !sheet.notifications.isEmpty { Text("Hear when its own payments land").muted() }
            }
        }
        Fact(String(localized: "Spending limit")) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    TextField("None", text: $limit)
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 110)
                    Text("sats").muted()
                }
                Text(raised ? String(localized: "Up to what the app asked for, \(Sats.format(msat: sheet.maxAmountMsat ?? 0)).")
                            : WalletWords.limit(limitMsat, renewal: sheet.renewal))
                    .muted()
                Text("Inside it, the app pays without asking you.").muted()
            }
        }
        Fact(String(localized: "Over the limit")) {
            Picker("Over the limit", selection: $overLimit) {
                Text("Ask me each time").tag(WalletConnection.OverBudget.ask)
                Text("Refuse").tag(WalletConnection.OverBudget.refuse)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
        }
        if let expires = sheet.expiresAt {
            Fact(String(localized: "Ends"), text: Date(timeIntervalSince1970: TimeInterval(expires)).formatted(date: .abbreviated, time: .shortened))
        }
    }

    /// The sheet has been up long enough that a click meant for the page
    /// cannot land on Connect.
    @State private var settled = false
}

/// How long a wallet sheet's yes waits after the sheet opens, and after
/// Pay arms, so a click or key meant for the page, or a double click, is
/// never the yes (the iPhone's `TouchPayButton.settle`).
enum WalletSheetSettle {
    static let delay: Duration = .milliseconds(700)

    static func wait() async -> Bool {
        (try? await Task.sleep(for: delay)) != nil
    }
}

/// The PAYMENT sheet for one payment over an app's limit (WALLET.md §5.3):
/// the amount Peel decoded, who it pays (their name when a contact), the
/// memo or keysend's message, when it expires, the fee, and the app's own
/// words marked as its. Paid on a second click, as every payment here
/// (`PayButton`); the person's "confirm over" amount is not asked: over
/// the limit, an app's payment is always asked.
struct WalletPaymentSheetView: View {
    let sheet: WalletPaymentSheet
    let done: @MainActor (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(sheet.title) asks to pay")
                    .font(Theme.font(16, .semibold))
                Text(WalletWords.who(title: sheet.title, app: sheet.app, version: sheet.version, place: sheet.place,
                                     byOrg: sheet.byOrg))
                    .muted()
            }
            BigAmount(amount: Sats.number(msat: sheet.amountMsat), size: 30)
            FactList(labelWidth: 100) {
                let key = Formatting.shortKey(sheet.payee)
                Fact(String(localized: "To"), text: sheet.payeeName.map { "\($0) · \(key)" } ?? String(localized: "\(key), not a contact"))
                if let memo = sheet.memo { Fact(sheet.keysend ? String(localized: "Message") : String(localized: "Memo"), text: memo) }
                if let expires = sheet.expiresAt {
                    Fact(String(localized: "Expires"), text: Date(timeIntervalSince1970: TimeInterval(expires)).formatted(.relative(presentation: .named)))
                }
                Fact(String(localized: "Fee"), text: sheet.async ? String(localized: "Added on top, with 1 sat to reach them") : String(localized: "Added on top"))
                if let max = sheet.maxAmountMsat {
                    Fact(String(localized: "Limit"), text: String(localized: "\(Sats.format(msat: sheet.usedMsat)) of \(Sats.format(msat: max)) spent"))
                } else {
                    Fact(String(localized: "Limit"), text: String(localized: "None: it asks you each time"))
                }
            }
            if let comment = sheet.comment {
                Callout(.neutral, String(localized: "The app says"), detail: "“\(comment)”")
            }
            WalletPayFooter(amountMsat: sheet.amountMsat, done: done)
        }
        .font(Theme.font(13))
        .padding(24)
        .frame(width: 440)
    }
}

/// A wallet sheet's Decline and Pay: Pay arms, the second click pays, each
/// only once the sheet (then the armed button) has settled
/// (`WalletSheetSettle`); never on Return.
struct WalletPayFooter: View {
    let amountMsat: Int64
    let done: @MainActor (Bool) -> Void
    @State private var attempt = PaymentAttempt()
    @State private var settled = false
    /// Pay has been armed long enough that the click that armed it, doubled, cannot pay.
    @State private var armedSettled = false

    var body: some View {
        let amount = UInt64(max(amountMsat, 0))
        HStack {
            Spacer()
            Button("Decline") { done(false) }
                .buttonStyle(.peel(.outline))
                .keyboardShortcut(.cancelAction)
            PayButton(verb: String(localized: "Pay"), totalMsat: settled ? amount : nil, attempt: attempt,
                      send: { confirmed in confirmed == amount && armedSettled ? .sent : .needsConfirmation(msat: amount) },
                      sent: { done(true) }, isDefault: false, namesAmount: true)
        }
        .task { settled = await WalletSheetSettle.wait() }
        .task(id: attempt.armed) {
            armedSettled = false
            guard attempt.armed != nil else { return }
            armedSettled = await WalletSheetSettle.wait()
        }
    }
}

/// The CREDIT sheet (specs/WALLET.md §1.2): credit bought on a stranger's
/// strut server for a launch in its public app. The server by the host Peel
/// opened, the price as Peel decoded it, and the rest (the app, the
/// workflow, the credit it says the payment buys, its description) marked
/// as the server's. Paid on a second click, as every payment here.
struct WalletCreditSheetView: View {
    let sheet: WalletCreditSheet
    let done: @MainActor (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(WalletWords.creditTitle(sheet))
                    .font(Theme.font(16, .semibold))
                Text(WalletWords.creditApp(sheet))
                    .muted()
            }
            BigAmount(amount: Sats.number(msat: sheet.amountMsat), size: 30)
            FactList(labelWidth: 100) {
                Fact(String(localized: "Runs"), text: sheet.workflow)
                Fact(String(localized: "Buys"), text: WalletWords.creditBuys(sheet))
                Fact(String(localized: "Expires"), text: Date(timeIntervalSince1970: TimeInterval(sheet.expiresAt)).formatted(.relative(presentation: .named)))
                Fact(String(localized: "Fee"), text: String(localized: "Added on top"))
            }
            Callout(.neutral, String(localized: "The server says"), detail: "“\(sheet.description)”")
            Text(WalletWords.creditNote(sheet))
                .muted()
            WalletPayFooter(amountMsat: sheet.amountMsat, done: done)
        }
        .font(Theme.font(13))
        .padding(24)
        .frame(width: 440)
    }
}

/// Account › Payments › Connected apps: each app (or server) the person
/// connected, what it may do, its spending limit and what it spent this
/// period, what happens over it, and Disconnect. The limit can be lowered
/// or raised here at any time.
struct ConnectedAppsSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsSection(String(localized: "Connected apps")) {
            if model.walletConnections.isEmpty {
                Fact(String(localized: "None yet")) {
                    Text("An app that asks to use your wallet appears here once you connect it. Inside its spending limit it pays without asking you.")
                        .muted()
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ForEach(model.walletConnections) { connection in
                    ConnectedAppRow(connection: connection)
                }
            }
        }
    }
}

private struct ConnectedAppRow: View {
    @Environment(AppModel.self) private var model
    let connection: WalletConnection
    @State private var spent: (usedMsat: UInt64, renewsAt: Int64?)?
    @State private var editing = false
    @State private var limit = ""
    @State private var disconnecting = false

    var body: some View {
        Fact(connection.title) {
            VStack(alignment: .leading, spacing: 6) {
                Text(connection.place).muted()
                if let signIn = connection.signIn { Text(WalletWords.signsIn(signIn, to: connection.place)) }
                if !connection.methods.isEmpty { walletRows }
                HStack(spacing: 8) {
                    if !editing, !connection.methods.isEmpty {
                        Button("Change limit") {
                            limit = connection.maxAmountMsat.map { String($0 / 1000) } ?? ""
                            editing = true
                        }
                        .buttonStyle(.peel(.outline))
                    }
                    if disconnecting {
                        Button("Disconnect \(connection.title)") { model.revokeWalletConnection(connection.key) }
                            .buttonStyle(.peel(.destructive))
                        Button("Keep") { disconnecting = false }.buttonStyle(.peel(.outline))
                    } else {
                        Button("Disconnect") { disconnecting = true }.buttonStyle(.peel(.outline))
                    }
                }
            }
        }
        .task(id: connection) { spent = await model.walletUsage(connection.key) }
    }

    /// What it may spend: its methods, the limit and what it spent, over it.
    @ViewBuilder private var walletRows: some View {
        ForEach(WalletWords.methods(connection.methods), id: \.self) { Text($0).muted() }
        Text(WalletWords.limit(connection.maxAmountMsat, renewal: connection.renewal))
        if let spent, connection.maxAmountMsat != nil {
            Text(spent.renewsAt.map { String(localized: "\(Sats.format(msat: spent.usedMsat)) spent, renews \(Date(timeIntervalSince1970: TimeInterval($0)).formatted(.relative(presentation: .named)))") }
                 ?? String(localized: "\(Sats.format(msat: spent.usedMsat)) spent"))
                .monospacedDigit()
                .muted()
        }
        Picker("Over the limit", selection: Binding(
            get: { connection.overBudget }, set: { model.setOverLimit(connection.key, $0) }
        )) {
            Text("Over the limit, ask me").tag(WalletConnection.OverBudget.ask)
            Text("Over the limit, refuse").tag(WalletConnection.OverBudget.refuse)
        }
        .labelsHidden()
        .fixedSize()
        if editing {
            HStack(spacing: 6) {
                TextField("None", text: $limit)
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    .frame(width: 110)
                Text("sats").muted()
                Button("Save") {
                    model.setSpendingLimit(connection.key, msat: Sats.msat(limit).map(Int64.init(clamping:)))
                    editing = false
                }
                .buttonStyle(.peel(.primary))
                Button("Cancel") { editing = false }.buttonStyle(.peel(.outline))
            }
        }
    }
}
