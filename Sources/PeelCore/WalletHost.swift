import Foundation

/// An invoice as the wallet decodes it: what the host shows and counts,
/// never what the app said about it.
public struct WalletInvoice: Sendable, Equatable {
    public var bolt11: String
    public var paymentHash: String
    /// msat; 0 when it names no amount.
    public var amountMsat: Int64
    public var payee: String
    public var memo: String
    /// Unix seconds.
    public var expiresAt: Int64?

    public init(bolt11: String, paymentHash: String, amountMsat: Int64, payee: String, memo: String, expiresAt: Int64?) {
        self.bolt11 = bolt11
        self.paymentHash = paymentHash
        self.amountMsat = amountMsat
        self.payee = payee
        self.memo = memo
        self.expiresAt = expiresAt
    }
}

/// A payment an app asked for, as the host decoded it.
public enum WalletPayment: Sendable, Equatable {
    case invoice(WalletInvoice)
    /// `routeHint` is the core's `<lsp_pubkey>_<scid>`; `data` rides in record 13377331.
    case keysend(pubkey: String, amountMsat: Int64, routeHint: String?, data: Data?)

    public var amountMsat: Int64 {
        switch self {
        case .invoice(let invoice): invoice.amountMsat
        case .keysend(_, let amount, _, _): amount
        }
    }
}

/// The wallet behind the host: Peel's Sphinx account (`EngineWallet`), or a
/// scripted one in the tests. Every refusal is a `WalletError`.
public protocol AppWallet: Sendable {
    /// For `get_info`: bitcoin, testnet, signet or regtest.
    func network() async -> String
    /// Reads an invoice; a `BAD_REQUEST` when it cannot.
    func decode(invoice: String) async throws -> WalletInvoice
    /// What stops this payment before anyone is asked (an expired invoice,
    /// the balance); nil when nothing does.
    func problem(paying payment: WalletPayment) async -> WalletError?
    /// Pays through `tag`'s connection, within `tag.budget` checked with the
    /// payment's own write (a `QUOTA_EXCEEDED` when it does not fit, and
    /// nothing sent). Answers once the wallet accepted it.
    func pay(_ payment: WalletPayment, for tag: Engine.WalletTag) async throws -> WalletRecord
    func makeInvoice(amountMsat: Int64, description: String, for tag: Engine.WalletTag) async throws -> WalletRecord
    /// A connection's transactions, newest first.
    func records(connection: String) async throws -> [WalletRecord]
    /// What can be spent now, in msat.
    func balance() async throws -> Int64
    /// The name Peel knows a payee by, when it is a contact.
    func payeeName(_ pubkey: String) async -> String?
    /// Each app transaction that settled or failed (an invoice made: settled
    /// or expired), as it happens.
    func updates() -> AsyncStream<WalletRecord>
    /// Signs a visitor in: `challenge` (only ever a strut visitor
    /// challenge, which the host checked first) with the account's key,
    /// its Sphinx address beside it, or with a key of the challenge's host
    /// alone, no address. Every way a sign-in is answered sends its `result`.
    func signVisitor(_ challenge: VisitorChallenge, as key: SignInKey) async throws -> VisitorSignature
    /// Whether it can sign with a key of one domain alone (`SignInKey.domain`).
    var signsPerDomain: Bool { get }
}

/// Who a message is from, as Peel itself knows it, never as the page says.
public enum WalletScope: Sendable, Hashable {
    /// The Mac: an app on Peel's own strut, whose UI Peel ships; `peer` is
    /// the peer of that strut it lives on, nil for the person's own.
    case app(peer: String?, name: String)
    /// The iPhone: a linked Stadeum server (`BoxLink.peer`), whose own
    /// strut's UI is the main frame and can name any of its apps, so the
    /// server is what is trusted.
    case org(peer: String)
    /// The Mac: a stranger's public app, which Peel's own strut's UI hosts
    /// (strut's remote mode, `?app=<name>&public=1&from=<seller>`): the
    /// seller's base URL (`Seller.base`) and the app, as that address names
    /// them. Only the app's sandboxed frame is the stranger's.
    case remote(seller: URL, name: String)
    /// The iPhone: a page Peel loaded itself from a box it is not linked
    /// to (strut's R7, "direct open"). The box's own code is the main
    /// frame and can claim anything, so only the origin Peel loaded is
    /// trusted: `scheme://host[:port]`.
    case origin(String)

    /// The connection's key (`WalletConnection.key`).
    public var key: String {
        switch self {
        case .app(let peer, let name): "app:\(peer ?? "")/\(name)"
        case .org(let peer): "org:\(peer)"
        case .remote(let seller, let name): "remote:\(name)@\(seller.absoluteString)"
        case .origin(let origin): "origin:\(origin)"
        }
    }

    /// The host of a stranger's public app, from Peel's own record: the
    /// seller's (the Mac), the origin Peel loaded (the iPhone). What a
    /// sign-in challenge must name, and the server a credit sheet names.
    /// Nil where the person is no visitor: a page of their own strut or a
    /// linked server's knows who is looking, and buys nothing from them.
    public var visitorHost: String? {
        switch self {
        case .app, .org: nil
        case .remote(let seller, _): Seller.host(of: seller)
        case .origin(let origin): URL(string: origin).flatMap(Seller.host(of:))
        }
    }
}

/// The app a message names (strut's `NativeWalletApp`): the version
/// hosted, its title and its `app.yaml` `wallet:` request.
public struct WalletApp: Sendable, Equatable {
    public var name: String
    public var version: String
    public var peer: String?
    public var title: String
    /// The request, checked (`WalletProtocol.connectionRequestProblems`);
    /// nil when it asks for none, or for one that is not a request.
    public var request: WalletRequest?

    /// strut's `nativeAppKey`: `<peer>/<name>`.
    public var key: String { "\(peer ?? "")/\(name)" }

    public init(name: String, version: String, peer: String?, title: String, request: WalletRequest?) {
        self.name = name
        self.version = version
        self.peer = peer
        self.title = title
        self.request = request
    }

    /// Read from a message's `app`; nil when it is not one.
    public init?(_ json: JSONValue?) {
        guard case .object(let o)? = json, let name = o["name"]?.string, !name.isEmpty,
              let version = o["version"]?.string else { return nil }
        let peer = o["peer"]?.string
        if o["peer"] != nil, o["peer"] != .null, peer == nil || peer!.isEmpty || peer!.contains("/") { return nil }
        self.init(
            name: name, version: version, peer: peer, title: o["title"]?.string ?? name,
            request: WalletRequest(o["request"])
        )
    }
}

/// An `app.yaml` `wallet:` block (NWC-08's request fields).
public struct WalletRequest: Sendable, Equatable {
    public var required: [WalletMethod]
    public var optional: [WalletMethod]
    public var notifications: [WalletNotificationType]
    public var maxAmountMsat: Int64?
    public var renewal: WalletRenewal?
    public var expiresAt: Int64?

    public init(
        required: [WalletMethod], optional: [WalletMethod] = [], notifications: [WalletNotificationType] = [],
        maxAmountMsat: Int64? = nil, renewal: WalletRenewal? = nil, expiresAt: Int64? = nil
    ) {
        self.required = required
        self.optional = optional
        self.notifications = notifications
        self.maxAmountMsat = maxAmountMsat
        self.renewal = renewal
        self.expiresAt = expiresAt
    }

    /// Nil for none (null, absent) and for anything the contract refuses.
    public init?(_ json: JSONValue?) {
        guard let json, json != .null, WalletProtocol.connectionRequestProblems(json).isEmpty,
              case .object(let r) = json else { return nil }
        func methods(_ key: String) -> [WalletMethod] {
            guard case .array(let list)? = r[key] else { return [] }
            var out: [WalletMethod] = []
            for m in list.compactMap({ $0.string.flatMap(WalletMethod.init) }) where !out.contains(m) { out.append(m) }
            return out
        }
        var notifications: [WalletNotificationType] = []
        if case .array(let list)? = r["notification_types"] {
            for n in list.compactMap({ $0.string.flatMap(WalletNotificationType.init) }) where !notifications.contains(n) {
                notifications.append(n)
            }
        }
        self.init(
            required: methods("request_methods"), optional: methods("optional_request_methods"),
            notifications: notifications, maxAmountMsat: WalletProtocol.integer(r["max_amount"]),
            renewal: r["renewal_period"]?.string.flatMap(WalletRenewal.init),
            expiresAt: WalletProtocol.integer(r["expires_at"])
        )
    }
}

/// What the CONNECT sheet shows: who asks, from Peel's own record of the
/// page, and what for.
public struct WalletConnectSheet: Sendable, Equatable {
    public var title: String
    public var app: String
    public var version: String
    /// Where it lives as the person reads it: "Yours", "@acme", a server's name.
    public var place: String
    /// On the iPhone: the server is who Peel knows; the app is named by the server's page.
    public var byOrg: Bool
    public var required: [WalletMethod]
    public var optional: [WalletMethod]
    public var notifications: [WalletNotificationType]
    public var maxAmountMsat: Int64?
    public var renewal: WalletRenewal
    public var expiresAt: Int64?
    /// What is already granted, when the version asks for more.
    public var held: WalletConnection?
    /// Whether it asks for the wallet (methods and a spending limit): not
    /// for a sign-in alone.
    public var asksWallet = true
    /// Signing the person in, asked on the same sheet; nil when not asked.
    public var signIn: SignInOffer?
}

/// Signing in, as the connection sheet asks it (strut's
/// plans/app-payments.md §4.4): to which host, from Peel's own record, and
/// as which keys.
public struct SignInOffer: Sendable, Equatable {
    /// The host the person signs in to.
    public var host: String
    /// The keys the person may pick, the account's own first. A challenge
    /// that takes only a key of its domain offers that alone.
    public var keys: [SignInKey]
}

/// The person's yes on a connect sheet.
public struct WalletConnectAnswer: Sendable, Equatable {
    /// The optional methods granted.
    public var optional: [WalletMethod]
    /// The budget: at most what was asked; nil for none (every payment asks).
    public var maxAmountMsat: Int64?
    public var overBudget: WalletConnection.OverBudget
    /// The key picked to sign in with, when the sheet asked.
    public var signIn: SignInKey?

    public init(
        optional: [WalletMethod], maxAmountMsat: Int64?, overBudget: WalletConnection.OverBudget = .ask,
        signIn: SignInKey? = nil
    ) {
        self.optional = optional
        self.maxAmountMsat = maxAmountMsat
        self.overBudget = overBudget
        self.signIn = signIn
    }

    /// Everything as asked, over budget asking, signing in with the first
    /// key offered.
    public static func asAsked(_ sheet: WalletConnectSheet) -> WalletConnectAnswer {
        WalletConnectAnswer(
            optional: sheet.optional, maxAmountMsat: sheet.maxAmountMsat, overBudget: .ask, signIn: sheet.signIn?.keys.first
        )
    }
}

/// What the PAYMENT sheet shows for one payment over budget: every amount
/// decoded by Peel, the app's own words marked as its.
public struct WalletPaymentSheet: Sendable, Equatable {
    public var title: String
    public var app: String
    public var version: String
    public var place: String
    public var byOrg: Bool
    public var amountMsat: Int64
    public var payee: String
    /// The contact's name, when Peel knows the payee.
    public var payeeName: String?
    /// The invoice's memo, or a keysend's message when it is text.
    public var memo: String?
    /// Unix seconds.
    public var expiresAt: Int64?
    /// The app's `metadata.comment`: its words, never Peel's.
    public var comment: String?
    public var keysend: Bool
    /// Sent the asynchronous way: a 1-sat ping goes with it.
    public var async: Bool
    public var usedMsat: Int64
    public var maxAmountMsat: Int64?
}

/// What the CREDIT sheet shows (specs/WALLET.md §1.2): credit bought on a
/// strut server for a visitor's page, one tap. The price is the invoice as
/// Peel decoded it; everything else is the seller's word, shown as its.
public struct WalletCreditSheet: Sendable, Equatable {
    /// The server the credit is bought on, by the host Peel knows.
    public var host: String
    /// The app's title, name and version, as the seller serves it.
    public var title: String
    public var app: String
    public var version: String
    /// The workflow the launch is for.
    public var workflow: String
    /// msat, decoded by Peel: the price.
    public var amountMsat: Int64
    /// The credit the seller says the payment buys, in dollars: its figure, never the price.
    public var usd: Double
    /// The seller's words for what it sells.
    public var description: String
    /// Unix seconds: when the invoice ends, as decoded.
    public var expiresAt: Int64
}

/// The person, for the sheets. An implementation draws a sheet and answers
/// once the person does; when its task is cancelled (Peel stopped waiting)
/// it takes the sheet down and returns at once.
public protocol WalletPerson: Sendable {
    /// The person's yes, or nil for no.
    func connect(_ sheet: WalletConnectSheet) async -> WalletConnectAnswer?
    func pay(_ sheet: WalletPaymentSheet) async -> Bool
    /// The person's yes to buying credit for a visitor's page.
    func buyCredit(_ sheet: WalletCreditSheet) async -> Bool
    /// Signed in without a sheet, within a connection: a toast, as for a
    /// payment within its limit.
    func signedIn(to host: String, as key: SignInKey) async
}

/// One message's sender, as the bridge knows it.
public struct WalletCaller: Sendable {
    public var scope: WalletScope
    /// Where it lives as the person reads it, from Peel's own record.
    public var place: String
    /// The person clicked or tapped in the page in the last few seconds:
    /// native events, which no script makes. No sheet opens without it.
    public var personActed: Bool
    public var person: any WalletPerson

    public init(scope: WalletScope, place: String, personActed: Bool, person: any WalletPerson) {
        self.scope = scope
        self.place = place
        self.personActed = personActed
        self.person = person
    }
}

/// A notification for the pages hosting an app: the whole
/// `window.strutWallet.notify` message (`envelope`).
public struct WalletPush: Sendable, Equatable {
    /// The connection it is for: a bridge sends it only to pages of that scope.
    public var connection: String
    /// `<peer>/<name>`, as strut names the app.
    public var app: String
    public var envelope: JSONValue
}

/// The native wallet host (strut's specs/WALLET.md, Peel's side;
/// docs/app-wallet.md): answers strut's UI relaying an app's
/// `strut/wallet/*` calls, and pushes its notifications. Everything is
/// decided here, never in the page: the params checked again, the
/// connection (`UNAUTHORIZED` with none, `RESTRICTED` for a method it does
/// not grant), the budget (pending counts, settled adds fees, failed
/// refunds, renewal, counted in the payment's own write), the sheets (only
/// after the person acted, one at a time, given up after `sheetTimeout`),
/// and notifications only of a connection's own transactions and types.
public actor WalletHost {
    /// What Peel's wallet offers: no Lightning Address yet.
    public static let offered: [WalletMethod] = [
        .connect, .getInfo, .payInvoice, .payKeysend, .makeInvoice, .lookupPayment, .lookupInvoice, .getBudget,
        .getBalance, .listTransactions,
    ]

    let storage: Storage
    let wallet: any AppWallet
    let now: @Sendable () -> Int64
    /// Unix milliseconds: when a sign-in challenge ends is judged to the millisecond.
    let nowMs: @Sendable () -> Int64
    let sheetTimeout: Duration
    private var sheetOpen = false
    /// What a page was last told of each transaction, by connection and id.
    private var told: [String: String] = [:]
    /// Pay calls in flight, by connection: their notifications wait for the answer.
    private var paying: [String: Int] = [:]
    private var held: [WalletRecord] = []
    /// Credit purchases being paid, by payment hash: a second `buy_credit`
    /// for one answers as that payment stands.
    private var crediting: [String: Task<WalletRecord, any Error>] = [:]
    /// The sheet up that its page may take down (`buy_credit_cancel`), by
    /// `<scope>|<payment hash>`.
    private var withdrawable: (key: String, withdraw: AsyncStream<Void>.Continuation)?
    /// The app each scope's page last asked a wallet for (`capability`):
    /// the wallet grant a sign-in's sheet asks for beside it.
    private var asked: [String: WalletApp] = [:]
    private var watching: Task<Void, Never>?
    private let pushes: AsyncStream<WalletPush>.Continuation
    /// Every notification for a page, as it happens.
    public nonisolated let notifications: AsyncStream<WalletPush>

    /// `now` is unix seconds. A sheet nobody answers is given up after
    /// `sheetTimeout`, before the page's own ten minutes, so a late yes
    /// never pays for a page that has stopped waiting.
    public init(
        storage: Storage, wallet: any AppWallet, now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) },
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        sheetTimeout: Duration = .seconds(9 * 60)
    ) {
        self.storage = storage
        self.wallet = wallet
        self.now = now
        self.nowMs = nowMs
        self.sheetTimeout = sheetTimeout
        (notifications, pushes) = AsyncStream.makeStream(of: WalletPush.self)
    }

    deinit {
        watching?.cancel()
        pushes.finish()
    }

    /// Starts following the wallet's transactions for notifications.
    public func start() {
        guard watching == nil else { return }
        let updates = wallet.updates()
        watching = Task { [weak self] in
            for await record in updates { await self?.updated(record) }
        }
    }

    public func stop() {
        watching?.cancel()
        watching = nil
    }

    /// What a connection has spent in its current period and when that
    /// renews: Connected apps.
    public func usage(of key: String) async -> (usedMsat: UInt64, renewsAt: Int64?)? {
        guard let connection = try? storage.walletConnection(key: key), let records = try? await wallet.records(connection: key)
        else { return nil }
        let period = WalletBudget.period(created: connection.createdAt, renewal: connection.renewal, now: now())
        return (WalletBudget.used(records.compactMap(\.entry), since: period.start), period.renewsAt)
    }

    // MARK: Messages

    /// One message from strut's UI (`NativeWalletMessage`, or the host's
    /// own `HostWalletMessage`), answered as a `NativeWalletReply`: always
    /// `{ result }` or `{ error }`.
    public func handle(_ message: JSONValue, from caller: WalletCaller) async -> JSONValue {
        guard case .object(let m) = message, WalletProtocol.integer(m["v"]) == 1, let op = m["op"]?.string else {
            return Self.reply(WalletError(.badRequest, "That is not a wallet message Peel reads."))
        }
        // The host's own (specs/WALLET.md §1.2): no app's call, no app connection named by the page.
        switch op {
        case "host_capability": return hostCapability(caller)
        case "sign_in": return await answer { try await self.signIn(m, caller) }
        case "buy_credit": return await answer { try await self.buyCredit(m, caller) }
        case "buy_credit_status": return await answer { try await self.creditStatus(m, caller) }
        case "buy_credit_cancel": return withdrawCredit(m, caller)
        default: break
        }
        guard let app = WalletApp(m["app"]) else {
            return Self.reply(WalletError(.badRequest, "That is not a wallet message Peel reads."))
        }
        // On the Mac, strut's UI names the app Peel itself opened.
        let shown: (peer: String?, name: String)? = switch caller.scope {
        case .app(let peer, let name): (peer, name)
        case .remote(_, let name): (nil, name)
        case .org, .origin: nil
        }
        if let shown, shown.peer != app.peer || shown.name != app.name {
            return Self.reply(WalletError(.restricted, "That is not the app this page shows."))
        }
        switch op {
        case "capability":
            if app.request != nil { asked[caller.scope.key] = app }
            return capability(app, caller)
        case "call":
            guard let name = m["method"]?.string else {
                return Self.reply(WalletError(.badRequest, "The call names no method."))
            }
            guard let method = WalletMethod(rawValue: name) else {
                return Self.reply(WalletError(.notImplemented, "Peel's wallet has no method \(TextLine.clean(name, max: 40))."))
            }
            return await answer { try await self.call(method, m["params"], app: app, caller: caller) }
        default:
            return Self.reply(WalletError(.badRequest, "That is not a wallet message Peel reads."))
        }
    }

    static func reply(_ error: WalletError) -> JSONValue { .object(["error": error.body]) }

    /// `{ result }`, or the refusal as `{ error }`.
    private func answer(_ run: () async throws -> JSONValue) async -> JSONValue {
        do {
            return .object(["result": try await run()])
        } catch let error as WalletError {
            return Self.reply(error)
        } catch {
            return Self.reply(WalletError(.internal, PeelError.readable(error)))
        }
    }

    private func capability(_ app: WalletApp, _ caller: WalletCaller) -> JSONValue {
        guard app.request != nil else { return Self.reply(WalletError(.restricted, "This app asks for no wallet.")) }
        // A connection that only signs the person in holds no wallet.
        let connected = (try? validConnection(caller.scope.key)).map { !($0?.methods.isEmpty ?? true) } ?? false
        return .object(["result": .object([
            "version": .int(Int64(WalletProtocol.version)),
            "methods": .array(Self.offered.map { .string($0.rawValue) }),
            "notifications": .array(WalletNotificationType.allCases.map { .string($0.rawValue) }),
            "wallet": .string("sphinx"),
            "connected": .bool(connected),
        ])])
    }

    /// One method: the params checked first, then what Peel offers, then
    /// the connection and what it grants.
    func call(_ method: WalletMethod, _ raw: JSONValue?, app: WalletApp, caller: WalletCaller) async throws -> JSONValue {
        let params = try WalletProtocol.checkParams(method, raw).get()
        guard Self.offered.contains(method) else {
            throw WalletError(.notImplemented, "Peel's wallet cannot do \(method.rawValue) yet.")
        }
        switch method {
        case .connect: return try await connect(app, caller)
        case .getInfo: return await info(try? validConnection(caller.scope.key))
        default: break
        }
        guard let connection = try validConnection(caller.scope.key) else {
            throw WalletError(.unauthorized, "This app is not connected to your wallet.")
        }
        guard connection.methods.contains(method) else {
            throw WalletError(.restricted, "You did not let this app use \(method.rawValue).")
        }
        let p = params.objectValue
        switch method {
        case .payInvoice, .payKeysend:
            return try await pay(method, p, app: app, caller: caller, connection: connection)
        case .makeInvoice:
            if p["description_hash"] != nil {
                throw WalletError(.notImplemented, "Peel's invoices carry a description, not its hash.")
            }
            let amount = WalletProtocol.integer(p["amount"]) ?? 0
            let record = try await wallet.makeInvoice(
                amountMsat: amount, description: p["description"]?.string ?? "",
                for: Engine.WalletTag(connection: connection.key, app: app.key)
            )
            return record.transaction
        case .lookupInvoice:
            let records = try await wallet.records(connection: connection.key)
            let hash = try await paymentHash(p)
            guard let record = records.first(where: { $0.paymentType == .bolt11 && $0.paymentHash == hash }) else {
                throw WalletError(.notFound, "No invoice of this app's is that one.")
            }
            return record.transaction
        case .lookupPayment:
            let records = try await wallet.records(connection: connection.key)
            let record: WalletRecord?
            if let id = p["transaction_id"]?.string {
                record = records.first { $0.transactionID == id }
            } else {
                let hash = try await paymentHash(p)
                record = records.first { $0.paymentHash == hash }
            }
            guard let record else { throw WalletError(.notFound, "No payment of this app's is that one.") }
            return record.lookup
        case .listTransactions:
            return try await list(p, connection: connection)
        case .getBudget:
            guard let max = connection.maxAmountMsat else { return .object([:]) }
            let period = WalletBudget.period(created: connection.createdAt, renewal: connection.renewal, now: now())
            let used = WalletBudget.used(try await entries(connection), since: period.start)
            var out: [String: JSONValue] = [
                "used_budget": .int(Int64(clamping: used)), "total_budget": .int(max),
                "renewal_period": .string(connection.renewal.rawValue),
            ]
            if let renews = period.renewsAt { out["renews_at"] = .int(renews) }
            return .object(out)
        case .getBalance:
            return .object(["balance": .int(try await wallet.balance())])
        case .connect, .getInfo, .payLightningAddress:
            throw WalletError(.notImplemented, "Peel's wallet cannot do \(method.rawValue) yet.")
        }
    }

    /// A connection that holds: kept, and not past its expiry.
    private func validConnection(_ key: String) throws -> WalletConnection? {
        guard let connection = try storage.walletConnection(key: key), !connection.isExpired(now: now()) else { return nil }
        return connection
    }

    private func info(_ connection: WalletConnection?) async -> JSONValue {
        let granted = connection?.methods.filter(Self.offered.contains) ?? []
        return .object([
            "network": .string(await wallet.network()),
            "methods": .array(([.connect, .getInfo] + granted).map { .string($0.rawValue) }),
            "notifications": .array((connection?.notificationTypes ?? []).map { .string($0.rawValue) }),
        ])
    }

    private func entries(_ connection: WalletConnection) async throws -> [WalletBudget.Entry] {
        try await wallet.records(connection: connection.key).compactMap(\.entry)
    }

    private func paymentHash(_ p: [String: JSONValue]) async throws -> String {
        if let hash = p["payment_hash"]?.string { return hash }
        guard let invoice = p["invoice"]?.string else { throw WalletError(.badRequest, "Give a payment hash or an invoice.") }
        return try await wallet.decode(invoice: invoice).paymentHash
    }

    private func list(_ p: [String: JSONValue], connection: WalletConnection) async throws -> JSONValue {
        let from = WalletProtocol.integer(p["from"]), until = WalletProtocol.integer(p["until"])
        let type = p["type"]?.string
        let unpaid = p["unpaid"] == .bool(true)
        let matching = try await wallet.records(connection: connection.key).filter { record in
            if let from, record.createdAt < from { return false }
            if let until, record.createdAt > until { return false }
            if let type, record.direction.rawValue != type { return false }
            // NWC-05: an invoice not paid only when asked for.
            if record.direction == .incoming, record.state != .settled, !unpaid { return false }
            return true
        }
        let offset = Int(WalletProtocol.integer(p["offset"]) ?? 0)
        let limit = Int(WalletProtocol.integer(p["limit"]) ?? WalletProtocol.listLimitMax)
        let page = matching.dropFirst(offset).prefix(limit)
        return .object([
            "transactions": .array(page.map(\.transaction)),
            "total_count": .int(Int64(matching.count)),
        ])
    }

    // MARK: Connect

    private func connect(_ app: WalletApp, _ caller: WalletCaller) async throws -> JSONValue {
        guard let request = app.request else { throw WalletError(.restricted, "This app asks for no wallet.") }
        let unoffered = request.required.filter { !Self.offered.contains($0) }
        guard unoffered.isEmpty else {
            throw WalletError(
                .notImplemented, "Peel's wallet cannot do \(unoffered.map(\.rawValue).joined(separator: ", ")), which this app needs."
            )
        }
        let held = try validConnection(caller.scope.key)
        if let held, Self.covers(held, request) { return .object(["connection": held.granted]) }
        guard caller.personActed else {
            throw WalletError(.restricted, "Peel asks you about a wallet only right after you click or tap in the app.")
        }
        let sheet = walletSheet(app, request, held: held, caller: caller)
        let person = caller.person
        guard let answer = try await askPerson({ await person.connect(sheet) }) else {
            throw WalletError(.userRejected, "You declined to connect this app.")
        }
        let connection = grant(answer, on: sheet, request, app: app, held: held, caller: caller)
        try storage.saveWalletConnection(connection)
        return .object(["connection": connection.granted])
    }

    /// Whether `held` already grants all `request` needs.
    private static func covers(_ held: WalletConnection, _ request: WalletRequest) -> Bool {
        request.required.allSatisfy(held.methods.contains) && request.notifications.allSatisfy(held.notificationTypes.contains)
    }

    /// The connection sheet for `app`'s wallet request, from Peel's own
    /// record of the page (`caller`) and what is `held`.
    private func walletSheet(_ app: WalletApp, _ request: WalletRequest, held: WalletConnection?, caller: WalletCaller) -> WalletConnectSheet {
        WalletConnectSheet(
            title: TextLine.clean(app.title, max: 80), app: TextLine.clean(app.name, max: 80),
            version: TextLine.clean(app.version, max: 20), place: caller.place, byOrg: Self.byOrg(caller.scope),
            required: request.required,
            optional: request.optional.filter { Self.offered.contains($0) && !request.required.contains($0) },
            notifications: request.notifications,
            // A version asking for more keeps the budget held when it names none.
            maxAmountMsat: request.maxAmountMsat ?? held?.maxAmountMsat,
            renewal: request.maxAmountMsat != nil ? request.renewal ?? .never : held?.renewal ?? .never,
            expiresAt: request.expiresAt ?? held?.expiresAt, held: held
        )
    }

    /// The connection the person's yes on `sheet` grants: what was asked,
    /// the optional methods they kept, a limit lowered only (never more than
    /// asked), and everything `held` keeps.
    private func grant(
        _ answer: WalletConnectAnswer, on sheet: WalletConnectSheet, _ request: WalletRequest, app: WalletApp,
        held: WalletConnection?, caller: WalletCaller
    ) -> WalletConnection {
        var max = answer.maxAmountMsat.map { Swift.max($0, 0) }
        if let asked = sheet.maxAmountMsat { max = max.map { min($0, asked) } }
        var methods = request.required
        for m in sheet.optional where answer.optional.contains(m) && !methods.contains(m) { methods.append(m) }
        for m in held?.methods ?? [] where !methods.contains(m) { methods.append(m) }
        var types = request.notifications
        for t in held?.notificationTypes ?? [] where !types.contains(t) { types.append(t) }
        return WalletConnection(
            key: caller.scope.key, app: app.key, title: sheet.title, place: caller.place, methods: methods,
            notificationTypes: types, maxAmountMsat: max == 0 ? nil : max, renewal: sheet.renewal,
            expiresAt: sheet.expiresAt, overBudget: answer.overBudget, createdAt: held?.createdAt ?? now(),
            signIn: held?.signIn
        )
    }

    // MARK: Sign in

    /// The page a worker's invite link names (`InviteLink.appOf`, its `a=`)
    /// signs a new account in as you, with no sheet and no tap (only the toast),
    /// from the first time Peel opens it after onboarding
    /// (docs/phases/13-worker-invite-iphone.md): written as Peel opens that
    /// page, before it loads, and only for a newly created account
    /// (`forNewAccount: true`). An existing account (`forNewAccount: false`)
    /// is never pre-granted and must go through the consent sheet. Called only
    /// for a link an invite carried during onboarding, never for a
    /// `peel://open` link, an open from the Apps list, or a link tapped on a
    /// device that already has an account.
    ///
    /// Keyed as that page's sheet-made grant is (`WalletScope.origin`, the
    /// link's origin exactly) so `signIn` finds it, and titled by its host until
    /// the app's first sign-in names it. A connection already there keeps its
    /// wallet grant and gains the sign-in; one that already signs in (a key the
    /// person chose) is left as it is; an expired one counts as none. True when
    /// it wrote.
    @discardableResult
    public static func grantInvitePage(
        _ link: PublicAppLink,
        forNewAccount: Bool,
        storage: Storage,
        now: Int64
    ) throws -> Bool {
        guard forNewAccount else { return false }
        let key = WalletScope.origin(link.origin).key
        let held = try storage.walletConnection(key: key).flatMap { $0.isExpired(now: now) ? nil : $0 }
        if held?.signIn != nil { return false }
        var connection = held ?? WalletConnection(
            key: key, app: "/\(link.app ?? "")", title: link.host, place: link.host, methods: [], notificationTypes: [],
            maxAmountMsat: nil, renewal: .never, expiresAt: nil, overBudget: .ask, createdAt: now
        )
        connection.signIn = .root
        try storage.saveWalletConnection(connection)
        return true
    }

    /// The host's own ops (specs/WALLET.md §1.2), which only a stranger's
    /// public app that Peel opened may send.
    static let visitorOps = ["buy_credit", "buy_credit_status", "buy_credit_cancel", "sign_in"]

    /// What `host_capability` answers: the host's own ops this page may send.
    /// `account: false` tells strut not to render its visitor account overlay
    /// (the pill/dot) inside Peel, where users do not sign out of individual apps.
    private func hostCapability(_ caller: WalletCaller) -> JSONValue {
        .object(["result": .object([
            "version": .int(Int64(WalletProtocol.version)),
            "ops": .array(caller.scope.visitorHost == nil ? [] : Self.visitorOps.map(JSONValue.string)),
            "wallet": .string("Peel"),
            "account": .bool(false),
        ])])
    }

    /// Signs the visitor in (`sign_in`, strut's plans/app-payments.md §4.4):
    /// only a strut visitor challenge, only for the host Peel's own record
    /// names (the seller the Mac's strut UI hosts, the origin the iPhone
    /// loaded), only before it ends; with the key the connection holds, or
    /// after the person's yes on the connection sheet, which keeps it.
    private func signIn(_ m: [String: JSONValue], _ caller: WalletCaller) async throws -> JSONValue {
        guard let host = caller.scope.visitorHost else {
            throw WalletError(.restricted, "Peel signs you in only to a public app it opened itself.")
        }
        let problems = SignInRequest.problems(.object(m), nowMs: nowMs(), host: host)
        guard problems.isEmpty, let request = SignInRequest(m), let challenge = VisitorChallenge(request.challenge) else {
            throw WalletError(.badRequest, "Peel does not sign that: \(problems.first ?? "it is not a sign-in").")
        }
        // One that names a person links Peel to them, which is asked in those words (`StadeumSignInController`), never by a page.
        guard challenge.person == nil else {
            throw WalletError(.badRequest, "Peel does not sign that: it links Peel to someone, and is not a sign-in.")
        }
        // The Mac: the page is Peel's own strut UI, and names the seller Peel opened.
        if case .remote(let seller, _) = caller.scope, Seller.base(request.seller)?.absoluteString != seller.absoluteString {
            throw WalletError(.badRequest, "That is not the server this page shows.")
        }
        if challenge.visitorKey == .domain, !wallet.signsPerDomain {
            throw WalletError(.notImplemented, "This app takes a new identity for it alone, which Peel cannot sign in as yet.")
        }
        let held = try validConnection(caller.scope.key)
        // A challenge for the account's key takes either; one for the domain's, that alone.
        if let key = held?.signIn, challenge.visitorKey == .root || key == .domain {
            // A grant made before any app of its origin said its name (an invite's page, `grantInvitePage`) is titled by
            // its place until then: the first sign-in through it names it as the sheet would have. A title the person's
            // sheet already set is never replaced. As on Android (WalletHost.kt's fast path).
            if let held, held.title == held.place {
                let title = TextLine.clean(request.app.title, max: 80), name = TextLine.clean(request.app.name, max: 80)
                if !title.isEmpty, title != held.title {
                    var named = held
                    named.app = "/\(name)"
                    named.title = title
                    try storage.saveWalletConnection(named)
                }
            }
            let signature = try await wallet.signVisitor(challenge, as: key)
            await caller.person.signedIn(to: host, as: key)
            return signature.result
        }
        guard caller.personActed else {
            throw WalletError(.restricted, "Peel asks you to sign in only right after you click or tap in the app.")
        }
        // Exactly the key the challenge names: a root one offers the account's alone, even where Peel can sign per domain
        // (docs/phases/13-worker-invite-iphone.md, as on Android: a worker is not asked to understand the choice, and a
        // new identity could never be paid).
        let keys: [SignInKey] = [challenge.visitorKey]
        let offer = SignInOffer(host: host, keys: keys)
        // ONE sheet: the wallet this page asked for beside signing in, when it is not held yet.
        let app = WalletApp(
            name: request.app.name, version: request.app.version, peer: nil, title: request.app.title, request: nil
        )
        let wanted = asked[caller.scope.key].flatMap { asked -> (WalletApp, WalletRequest)? in
            guard let r = asked.request, r.required.allSatisfy(Self.offered.contains), held.map({ !Self.covers($0, r) }) ?? true
            else { return nil }
            return (asked, r)
        }
        var sheet = wanted.map { walletSheet($0.0, $0.1, held: held, caller: caller) } ?? WalletConnectSheet(
            title: TextLine.clean(app.title, max: 80), app: TextLine.clean(app.name, max: 80),
            version: TextLine.clean(app.version, max: 20), place: caller.place, byOrg: Self.byOrg(caller.scope),
            required: [], optional: [], notifications: [], maxAmountMsat: nil, renewal: .never, expiresAt: nil, held: held,
            asksWallet: false
        )
        sheet.signIn = offer
        let person = caller.person, asking = sheet
        // Taken down when the challenge ends: the page stops waiting then.
        let left = Duration.milliseconds(max(challenge.expiresAtMs - nowMs(), 0))
        guard let answer = try await askPerson({ await person.connect(asking) }, timeout: min(left, sheetTimeout)),
              let key = answer.signIn, keys.contains(key) else {
            throw WalletError(.userRejected, "You declined to sign in.")
        }
        // As it stands now: one the person revoked while the sheet was up stays revoked.
        let current = try validConnection(caller.scope.key)
        var connection = wanted.map { grant(answer, on: sheet, $0.1, app: $0.0, held: current, caller: caller) } ?? current
            ?? WalletConnection(
                key: caller.scope.key, app: app.key, title: sheet.title, place: caller.place, methods: [], notificationTypes: [],
                maxAmountMsat: nil, renewal: .never, expiresAt: nil, overBudget: .ask, createdAt: now()
            )
        connection.signIn = key
        try storage.saveWalletConnection(connection)
        guard challenge.expiresAtMs > nowMs() else {
            throw WalletError(.restricted, "The sign-in ran out of time while you were asked. Sign in again.")
        }
        return try await wallet.signVisitor(challenge, as: key).result
    }


    /// Whether the app is named by the page rather than known to Peel: a
    /// linked server's own UI, or a stranger's box Peel loaded.
    private static func byOrg(_ scope: WalletScope) -> Bool {
        switch scope {
        case .org, .origin: true
        case .app, .remote: false
        }
    }

    // MARK: Credit

    /// The connection a scope's credit purchases are kept under: no app's
    /// (no budget counts them, no page is notified), but read back by
    /// payment hash for `buy_credit_status` and a repeated `buy_credit`.
    static func creditKey(_ scope: WalletScope) -> String { "credit:\(scope.key)" }

    /// Buys credit on a strut server for a visitor's page (`buy_credit`,
    /// specs/WALLET.md §1.2): only where Peel opened a stranger's public
    /// app, only an invoice Peel decoded to the purchase's own amount and
    /// hash, never one payment hash twice, and always on the person's yes to
    /// its own sheet, which comes down when the invoice ends. Answers once
    /// the payment is sent, as a pay method does.
    private func buyCredit(_ m: [String: JSONValue], _ caller: WalletCaller) async throws -> JSONValue {
        guard let host = caller.scope.visitorHost else {
            throw WalletError(.restricted, "Peel buys credit only for a public app it opened itself.")
        }
        let problems = CreditPurchase.problems(m["purchase"] ?? .null)
        guard problems.isEmpty, let purchase = CreditPurchase(m["purchase"]) else {
            throw WalletError(.badRequest, "Peel does not pay that: \(problems.first ?? "it is not a purchase").")
        }
        // The Mac: the page is Peel's own strut UI, and names the seller Peel opened.
        if case .remote(let seller, _) = caller.scope, Seller.base(purchase.seller)?.absoluteString != seller.absoluteString {
            throw WalletError(.badRequest, "That is not the server this page shows.")
        }
        let key = Self.creditKey(caller.scope), hash = purchase.paymentHash
        // Never one payment hash twice: one paid, or being paid, answers as it stands, with no sheet.
        if let sent = try await creditPayment(hash, key: key) { return sent.payment }
        let invoice = try await wallet.decode(invoice: purchase.invoice)
        guard invoice.amountMsat == purchase.amountMsat, invoice.paymentHash == hash else {
            throw WalletError(.badRequest, "The invoice is not the one the server describes.")
        }
        let ends = min(invoice.expiresAt ?? purchase.expiresAt, purchase.expiresAt)
        guard ends > now() else { throw WalletError(.badRequest, "The invoice has ended.") }
        if let problem = await wallet.problem(paying: .invoice(invoice)) { throw problem }
        guard caller.personActed else {
            throw WalletError(.restricted, "Peel asks you to pay only right after you click or tap in the app.")
        }
        let sheet = WalletCreditSheet(
            host: host, title: TextLine.clean(purchase.app.title, max: 80), app: TextLine.clean(purchase.app.name, max: 80),
            version: TextLine.clean(purchase.app.version, max: 20), workflow: TextLine.clean(purchase.workflow, max: 120),
            amountMsat: invoice.amountMsat, usd: purchase.usd, description: TextLine.block(purchase.description, max: 500),
            expiresAt: ends
        )
        let person = caller.person
        guard try await askPerson(
            { await person.buyCredit(sheet) }, timeout: min(.seconds(ends - now()), sheetTimeout),
            withdrawnBy: "\(caller.scope.key)|\(hash)"
        ) else {
            throw WalletError(.userRejected, "You declined to buy the credit.")
        }
        guard ends > now() else { throw WalletError(.restricted, "The invoice ended while you were asked.") }
        let wallet = wallet
        let paying = Task { try await wallet.pay(.invoice(invoice), for: Engine.WalletTag(connection: key, app: purchase.app.name)) }
        crediting[hash] = paying
        defer { crediting[hash] = nil }
        return try await paying.value.payment
    }

    /// Where a purchase this page made stands now (`buy_credit_status`):
    /// pending, settled with its preimage when Peel has it, or failed;
    /// `NOT_FOUND` for a hash it never paid for this page.
    private func creditStatus(_ m: [String: JSONValue], _ caller: WalletCaller) async throws -> JSONValue {
        guard caller.scope.visitorHost != nil else {
            throw WalletError(.restricted, "Peel buys credit only for a public app it opened itself.")
        }
        guard let hash = m["payment_hash"]?.string, WalletProtocol.isHash(hash) else {
            throw WalletError(.badRequest, "payment_hash must be 64 hex")
        }
        guard let sent = try await creditPayment(hash, key: Self.creditKey(caller.scope)) else {
            throw WalletError(.notFound, "Peel paid no such invoice for this page.")
        }
        return sent.payment
    }

    /// The payment of `hash` under `key`: the one being paid, or the one kept.
    private func creditPayment(_ hash: String, key: String) async throws -> WalletRecord? {
        if let paying = crediting[hash] { return try await paying.value }
        return try await wallet.records(connection: key).first { $0.paymentHash == hash && $0.direction == .outgoing }
    }

    /// `buy_credit_cancel`: the page stopped waiting, so a credit sheet of
    /// its still up comes down and its purchase is declined; a payment
    /// already sent stands.
    private func withdrawCredit(_ m: [String: JSONValue], _ caller: WalletCaller) -> JSONValue {
        if let hash = m["payment_hash"]?.string, let sheet = withdrawable, sheet.key == "\(caller.scope.key)|\(hash)" {
            sheet.withdraw.yield()
        }
        return .object(["result": .object([:])])
    }

    // MARK: Pay

    private func pay(
        _ method: WalletMethod, _ p: [String: JSONValue], app: WalletApp, caller: WalletCaller, connection: WalletConnection
    ) async throws -> JSONValue {
        let payment = try await decodedPayment(method, p)
        if let problem = await wallet.problem(paying: payment) { throw problem }
        let amount = UInt64(max(payment.amountMsat, 0))
        let period = WalletBudget.period(created: connection.createdAt, renewal: connection.renewal, now: now())
        if let max = connection.maxAmountMsat {
            let within = WalletBudget.Guard(limitMsat: UInt64(max), since: period.start)
            if within.admits(amount, beside: try await entries(connection)) {
                do {
                    return try await paid(payment, connection: connection, app: app, budget: within)
                } catch let error as WalletError where error.code == .quotaExceeded {
                    // Another payment took the room meanwhile: over budget after all.
                }
            }
        }
        switch connection.overBudget {
        case .refuse:
            throw WalletError(.quotaExceeded, "That is over what you let this app spend.")
        case .ask:
            guard caller.personActed else {
                throw WalletError(.restricted, "Peel asks you to pay only right after you click or tap in the app.")
            }
            let sheet = await paymentSheet(payment, p, app: app, caller: caller, connection: connection, since: period.start)
            let person = caller.person
            guard try await askPerson({ await person.pay(sheet) }) else {
                throw WalletError(.userRejected, "You declined the payment.")
            }
            // Approved on its own sheet: counted, not limited.
            return try await paid(payment, connection: connection, app: app,
                                  budget: WalletBudget.Guard(limitMsat: nil, since: period.start))
        }
    }

    /// Pays, and answers with the payment as the page is told it; the
    /// notifications for this connection wait for the answer.
    private func paid(
        _ payment: WalletPayment, connection: WalletConnection, app: WalletApp, budget: WalletBudget.Guard
    ) async throws -> JSONValue {
        paying[connection.key, default: 0] += 1
        defer {
            paying[connection.key, default: 1] -= 1
            if paying[connection.key] == 0 {
                paying[connection.key] = nil
                let waiting = held.filter { $0.connection == connection.key }
                held.removeAll { $0.connection == connection.key }
                for record in waiting { notify(record) }
            }
        }
        let record = try await wallet.pay(payment, for: Engine.WalletTag(connection: connection.key, app: app.key, budget: budget))
        let answer = record.payment
        told[Self.toldKey(record)] = answer.objectValue["state"]?.string
        return answer
    }

    /// The payment as Peel reads it: the amount from the invoice, never
    /// from the app; what the Sphinx core cannot send refused as
    /// `NOT_IMPLEMENTED`.
    private func decodedPayment(_ method: WalletMethod, _ p: [String: JSONValue]) async throws -> WalletPayment {
        if method == .payInvoice {
            let invoice = try await wallet.decode(invoice: p["invoice"]?.string ?? "")
            if invoice.amountMsat <= 0 {
                throw p["amount"] != nil
                    ? WalletError(.notImplemented, "Peel pays only invoices that say how much.")
                    : WalletError(.badRequest, "The invoice names no amount.")
            }
            if p["amount"] != nil { throw WalletError(.badRequest, "The invoice names its own amount.") }
            return .invoice(invoice)
        }
        if p["preimage"] != nil { throw WalletError(.notImplemented, "Peel's wallet makes a keysend's preimage itself.") }
        var hint: String?
        if case .array(let routes)? = p["route_hints"] {
            guard routes.count == 1, case .array(let hops) = routes[0], hops.count == 1, case .object(let hop) = hops[0],
                  let pubkey = hop["pubkey"]?.string, let scid = hop["short_channel_id"]?.string,
                  let sphinx = SphinxAddress.routeHint(pubkey: pubkey, shortChannelID: scid) else {
                throw WalletError(.notImplemented, "Peel's wallet takes one route hint of one hop, with a decimal channel id.")
            }
            hint = sphinx
        }
        var data: Data?
        if case .array(let records)? = p["tlv_records"] {
            for case .object(let record) in records {
                guard WalletProtocol.integer(record["type"]) == WalletProtocol.sphinxTLVType,
                      let value = record["value"]?.string, let bytes = Data(hexString: value) else {
                    throw WalletError(.notImplemented, "Peel's wallet sends only Sphinx's record, \(WalletProtocol.sphinxTLVType).")
                }
                data = try Self.sphinxData(bytes)
            }
        }
        return .keysend(
            pubkey: p["pubkey"]?.string ?? "", amountMsat: WalletProtocol.integer(p["amount"]) ?? 0, routeHint: hint, data: data
        )
    }

    /// The core sends record 13377331 as base64 of its `data`, so a record
    /// whose value is base64 text is sent as the data it decodes to; any
    /// other value the core cannot send as it is.
    static func sphinxData(_ value: Data) throws -> Data {
        guard let text = String(data: value, encoding: .utf8), let data = Data(base64Encoded: text),
              data.base64EncodedString() == text else {
            throw WalletError(.notImplemented, "Sphinx's record carries base64 text; Peel cannot send this value as it is.")
        }
        return data
    }

    private func paymentSheet(
        _ payment: WalletPayment, _ p: [String: JSONValue], app: WalletApp, caller: WalletCaller,
        connection: WalletConnection, since: Int64
    ) async -> WalletPaymentSheet {
        let payee: String, memo: String?, expires: Int64?, keysend: Bool, async: Bool
        switch payment {
        case .invoice(let invoice):
            (payee, memo, expires, keysend, async) = (invoice.payee, invoice.memo.nilIfEmpty, invoice.expiresAt, false, false)
        case .keysend(let pubkey, _, let hint, let data):
            let words = data.flatMap { String(data: $0, encoding: .utf8) }
            (payee, memo, expires, keysend, async) = (pubkey, words, nil, true, hint != nil)
        }
        let comment = p["metadata"]?.objectValue["comment"]?.string
        let used = (try? await entries(connection)).map { WalletBudget.used($0, since: since) } ?? 0
        return WalletPaymentSheet(
            title: TextLine.clean(app.title, max: 80), app: TextLine.clean(app.name, max: 80),
            version: TextLine.clean(app.version, max: 20), place: caller.place, byOrg: Self.byOrg(caller.scope),
            amountMsat: payment.amountMsat, payee: payee, payeeName: await wallet.payeeName(payee),
            memo: memo.map { TextLine.block($0, max: 500) }.flatMap(\.nilIfEmpty), expiresAt: expires,
            comment: comment.map { TextLine.block($0, max: 500) }.flatMap(\.nilIfEmpty), keysend: keysend, async: async,
            usedMsat: Int64(clamping: used), maxAmountMsat: connection.maxAmountMsat
        )
    }

    // MARK: Sheets

    private enum Asked<T: Sendable>: Sendable {
        case answered(T)
        case timedOut
        case withdrawn
    }

    /// One sheet at a time (`RATE_LIMITED` beside one open), given up after
    /// `sheetTimeout` (`RESTRICTED`, the sheet taken down). With
    /// `withdrawnBy`, its page may take it down (`withdrawable`): a decline.
    private func askPerson<T: Sendable>(
        _ present: @escaping @Sendable () async -> T, timeout: Duration? = nil, withdrawnBy: String? = nil
    ) async throws -> T {
        guard !sheetOpen else {
            throw WalletError(.rateLimited, "Peel is already asking you something; answer that first.")
        }
        sheetOpen = true
        let (withdrawals, withdraw) = AsyncStream.makeStream(of: Void.self)
        if let withdrawnBy { withdrawable = (withdrawnBy, withdraw) }
        defer {
            sheetOpen = false
            withdrawable = nil
            withdraw.finish()
        }
        let timeout = timeout ?? sheetTimeout
        let outcome = await withTaskGroup(of: Asked<T>.self) { group in
            group.addTask { .answered(await present()) }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return .timedOut
            }
            if withdrawnBy != nil {
                group.addTask {
                    for await _ in withdrawals { return .withdrawn }
                    return .timedOut
                }
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        switch outcome {
        case .answered(let value): return value
        case .timedOut: throw WalletError(.restricted, "You did not answer in time.")
        case .withdrawn: throw WalletError(.userRejected, "The page stopped waiting, so Peel took its sheet down.")
        }
    }

    // MARK: Notifications

    private static func toldKey(_ record: WalletRecord) -> String {
        "\(record.connection)|\(record.direction.rawValue)|\(record.transactionID)"
    }

    /// A transaction moved: told to the pages of its connection, as the
    /// type it now is, when that connection holds the type, and once.
    func updated(_ record: WalletRecord) {
        if paying[record.connection] != nil {
            held.append(record)
        } else {
            notify(record)
        }
    }

    private func notify(_ record: WalletRecord) {
        let type: WalletNotificationType
        switch (record.direction, record.state) {
        case (.outgoing, .settled): type = .paymentSent
        case (.outgoing, .failed): type = .paymentFailed
        case (.incoming, .settled): type = .paymentReceived
        default: return
        }
        let key = Self.toldKey(record)
        guard told[key] != record.state.rawValue else { return }
        told[key] = record.state.rawValue
        guard let connection = try? validConnection(record.connection), connection.notificationTypes.contains(type) else {
            return
        }
        let notification: JSONValue = .object([
            "notification_type": .string(type.rawValue), "notification": record.transaction,
        ])
        let (peer, name) = Self.appParts(record.app)
        var app: [String: JSONValue] = ["name": .string(name)]
        if let peer { app["peer"] = .string(peer) }
        pushes.yield(WalletPush(
            connection: connection.key, app: record.app,
            envelope: .object(["v": .int(1), "app": .object(app), "notification": notification])
        ))
    }

    /// `<peer>/<name>` split at its first `/` (a peer id has none).
    static func appParts(_ key: String) -> (peer: String?, name: String) {
        guard let slash = key.firstIndex(of: "/") else { return (nil, key) }
        let peer = String(key[..<slash])
        return (peer.isEmpty ? nil : peer, String(key[key.index(after: slash)...]))
    }
}

extension JSONValue {
    /// The members of an object; empty for anything else.
    var objectValue: [String: JSONValue] {
        if case .object(let o) = self { return o }
        return [:]
    }
}
