import Foundation
import Sphinxrs

extension Engine {
    // MARK: - Payments and boosts

    /// Payments and boosts over this many msat need the person's confirmation
    /// (`Failure.needsConfirmation`); the app asks before calling again.
    /// 100 sats unless the person chose otherwise (Tom, 2026-10-07); 0 asks
    /// for every payment.
    public static let defaultPaymentConfirmationMsat: UInt64 = 100_000

    public func paymentConfirmationMsat() throws -> UInt64 {
        try storage.preference(.paymentConfirmationMsat) ?? Self.defaultPaymentConfirmationMsat
    }

    public func setPaymentConfirmation(msat: UInt64) throws {
        try set(.paymentConfirmationMsat, msat)
    }

    /// The balance the server last reported, in msat; nil until it has.
    public func balanceMsat() throws -> UInt64? {
        try storage.balanceMsat()
    }

    /// Boosts someone else's delivered message, as the Mac app does: type 29
    /// naming it by `replyUuid`. In a tribe the boost also pays the tribe's
    /// price per message and escrow, so the total is that plus `amountMsat`;
    /// the tribes server passes all of it to the message's author. Like
    /// `sendText`, a failure to deliver is reported through events, not
    /// thrown. Returns the tag the server will confirm.
    @discardableResult
    public func boost(messageID: Int64, amountMsat: UInt64, confirmedMsat: UInt64? = nil) async throws -> String? {
        try await boost(messageID: messageID, amountMsat: amountMsat, confirmation: .threshold(confirmedMsat))
    }

    /// Whether a payment is held to the confirmation threshold, and the
    /// amount the person confirmed if asked; or sent unasked (one-tap boost).
    enum Confirmation {
        case threshold(UInt64?)
        case unasked
    }

    private func boost(messageID: Int64, amountMsat: UInt64, confirmation: Confirmation) async throws -> String? {
        guard amountMsat > 0 else { throw Failure.invalidAmount }
        let (message, uuid) = try boostTarget(try storage.message(id: messageID))
        let tribe = try openTribe(message.chat)
        guard let total = Self.boostTotalMsat(tipMsat: amountMsat, in: tribe) else {
            throw Failure.insufficientBalance
        }
        try checkPayment(total, confirmation, reserveMsat: Self.pingMsat(toTribe: tribe != nil))
        let body = try Self.json(["content": "", "replyUuid": uuid])
        return try await deliver(body: body, to: message.chat, type: MessageType.boost, amountMsat: total, replacing: nil)
    }

    /// The official apps' one-tap boost (Tom, 2026-10-07: the same UX): the
    /// account's boost amount (`boostAmountMsat`) plus, in a tribe, its price
    /// and escrow, sent at once with no confirmation of any kind; the
    /// threshold, "Always confirm" included, is for a boost with an amount
    /// (`boost`, the CLI's), payments and invoices. The boost amount itself
    /// was approved when it was saved here (`setBoostAmount`). One that came
    /// from another device (the preferences file) and is over the threshold
    /// is not: until it is confirmed on this device (`confirmedMsat`, which
    /// then counts for later taps too), the tap throws `needsConfirmation`.
    /// Otherwise only the balance is checked. A message is boosted once this
    /// way (Tom, 2026-10-07): with any boost of ours on it, failed ones
    /// included (those offer Retry), a tap is ignored and returns nil, which
    /// also covers a double click.
    @discardableResult
    public func quickBoost(messageID: Int64, confirmedMsat: UInt64? = nil) async throws -> String? {
        if let message = try storage.message(id: messageID), let uuid = message.uuid,
           try storage.lastOwnBoost(on: uuid, in: message.chat) != nil {
            return nil
        }
        let stored = try storage.preference(.boostAmountMsat)
        let amount = stored ?? Self.defaultBoostAmountMsat
        let confirming = stored != nil && confirmedMsat == amount
        if stored != nil, !confirming, Self.needsConfirmation(
            amount, confirmedMsat: try storage.preference(.boostConfirmedMsat), thresholdMsat: try paymentConfirmationMsat()
        ) {
            throw Failure.needsConfirmation(amountMsat: amount)
        }
        let tag = try await boost(messageID: messageID, amountMsat: amount, confirmation: .unasked)
        // Confirmed for later taps only once this one has gone; the boost
        // has gone even if that is not recorded (the next tap asks again).
        if confirming { try? set(.boostConfirmedMsat, amount) }
        return tag
    }

    /// The official apps' default tip, 100 sats ("Default tip amount").
    public static let defaultBoostAmountMsat: UInt64 = 100_000

    public func boostAmountMsat() throws -> UInt64 {
        try storage.preference(.boostAmountMsat) ?? Self.defaultBoostAmountMsat
    }

    /// Every later one-tap boost sends this amount unasked, so one over the
    /// confirmation threshold must be confirmed (`confirmedMsat`) like a
    /// payment. Whole sats, as the official apps keep it (`tip_amount`). It
    /// is recorded as confirmed on this device; one set on another device
    /// is held to a confirmation here by `quickBoost`.
    public func setBoostAmount(msat: UInt64, confirmedMsat: UInt64? = nil) throws {
        guard msat > 0 else { throw Failure.invalidAmount }
        guard msat % 1000 == 0 else { throw Failure.partSat }
        if Self.needsConfirmation(msat, confirmedMsat: confirmedMsat, thresholdMsat: try paymentConfirmationMsat()) {
            throw Failure.needsConfirmation(amountMsat: msat)
        }
        try set(.boostConfirmedMsat, msat)
        try set(.boostAmountMsat, msat)
    }

    /// Whether `amountMsat` must be confirmed first: over the threshold (0
    /// asks for everything) and not confirmed for exactly this amount.
    static func needsConfirmation(_ amountMsat: UInt64, confirmedMsat: UInt64?, thresholdMsat: UInt64) -> Bool {
        confirmedMsat != amountMsat && amountMsat > thresholdMsat
    }

    /// What a boost with this tip pays: in a tribe its price per message and
    /// escrow (`Tribe.paymentPriceMsat`) plus the tip, else the tip; nil if
    /// it cannot be counted.
    static func boostTotalMsat(tipMsat: UInt64, in tribe: Tribe?) -> UInt64? {
        let (total, overflow) = (tribe?.paymentPriceMsat ?? 0).addingReportingOverflow(tipMsat)
        return overflow ? nil : total
    }

    /// The message a boost is for, and its uuid, if it may be boosted
    /// (`Message.isBoostable`), for a new boost and a retry alike.
    func boostTarget(_ message: Message?) throws -> (Message, String) {
        guard let message, message.isBoostable, let uuid = message.uuid, MessageUUID.isValid(uuid) else {
            throw Failure.notBoostable
        }
        return (message, uuid)
    }

    /// Sends sats to a contact in their chat with an optional note (type 5),
    /// as the Mac app's payment does. Only to a person: in a tribe it would
    /// pay the tribes server. `template` (a muid from `paymentTemplates`)
    /// adds a picture: a media token for it, nothing else about the payment
    /// changes. Delivery is reported as for `sendText`.
    @discardableResult
    public func sendPayment(
        to pubkey: String, amountMsat: UInt64, text: String = "", template: String? = nil, confirmedMsat: UInt64? = nil
    ) async throws -> String? {
        guard amountMsat > 0 else { throw Failure.invalidAmount }
        guard tribes[pubkey] == nil else { throw Failure.paymentToTribe }
        guard Self.isPerson(pubkey, in: state) == true else { throw Failure.notAContact }
        try checkPayment(amountMsat, .threshold(confirmedMsat), reserveMsat: Self.pingMsat(toTribe: false))
        let token = try template.map { try templateToken(muid: $0, to: pubkey) }
        let body = try PaymentTemplate.paymentBody(text: text, token: token)
        return try await deliver(
            body: body, to: pubkey, type: MessageType.directPayment, amountMsat: amountMsat, replacing: nil
        )
    }

    /// What a send to a person costs on top of its amount: the core sends
    /// their sats the asynchronous way, with a 1-sat ping to their server
    /// that the sender pays (`PING_PRICE` in `ping/asyncpay.rs`; integration
    /// finding 1). Payments, boosts and paid attachments in a direct message
    /// and the key exchange's sats carry it; a tribe's messages, boosts and
    /// join and an invite's keysend do not. Counted against the balance
    /// only: what is shown and confirmed stays the amount (Tom, 2026-10-09).
    public static func pingMsat(toTribe: Bool) -> UInt64 {
        toTribe ? 0 : UInt64(Storage.pingPriceMsat)
    }

    /// Refuses an amount over the last balance the server reported, less
    /// what is still waiting for people to come online (the server takes
    /// those sats only then, `Storage.spendableMsat`) and less
    /// `reserveMsat` kept back for routing fees or a ping; or over the confirmation
    /// threshold unless the person confirmed exactly this amount (a
    /// confirmation never covers a total that changed since, such as a tribe
    /// raising its price between the two clicks). A one-tap boost
    /// (`.unasked`) is checked against the balance only.
    func checkPayment(_ amountMsat: UInt64, _ confirmation: Confirmation, reserveMsat: UInt64 = 0) throws {
        guard let balance = try storage.spendableMsat() else { throw Failure.balanceUnknown }
        let (needed, overflow) = amountMsat.addingReportingOverflow(reserveMsat)
        guard !overflow, needed <= balance else { throw Failure.insufficientBalance }
        if case .threshold(let confirmedMsat) = confirmation,
           Self.needsConfirmation(amountMsat, confirmedMsat: confirmedMsat, thresholdMsat: try paymentConfirmationMsat()) {
            throw Failure.needsConfirmation(amountMsat: amountMsat)
        }
    }

    // MARK: - Invoices and payment history

    /// What paying an invoice keeps back for routing fees when checking the
    /// balance: 1%, at least 10 sats. The fee itself is known only after.
    public static func feeReserveMsat(for amountMsat: UInt64) -> UInt64 {
        max(amountMsat / 100, 10_000)
    }

    /// The largest invoice `spendableMsat` pays with its fee reserve beside
    /// it, in whole sats (an invoice is made for whole sats): the "up to"
    /// Send shows before someone makes an invoice elsewhere, such as at an
    /// exchange. 0 when it pays none.
    public static func maxInvoiceMsat(spendableMsat: UInt64) -> UInt64 {
        var low: UInt64 = 0
        var high = spendableMsat
        while low < high {
            let gap = high - low
            let mid = low + gap / 2 + gap % 2
            let (needed, overflow) = mid.addingReportingOverflow(feeReserveMsat(for: mid))
            if !overflow && needed <= spendableMsat { low = mid } else { high = mid - 1 }
        }
        return low / Sats.msatPerSat * Sats.msatPerSat
    }

    /// Fetches a page of the server's payment history, newest first, older
    /// than `before` (milliseconds; nil for the newest), and stores it.
    /// Returns how many rows came: fewer than a page means the end.
    @discardableResult
    public func fetchPaymentHistory(before: Int64? = nil) async throws -> Int {
        try await fetchPaymentPage(before: before).count
    }

    /// Fetches the page of the server's history older than what is stored.
    /// Returns how many rows came: fewer than a page means the end.
    @discardableResult
    public func fetchOlderPaymentHistory() async throws -> Int {
        try await fetchPaymentHistory(before: storage.oldestPaymentTimestamp())
    }

    /// Fetches what is new since the history was last fetched: the newest
    /// page, and older ones until they reach what is stored, so a busy spell
    /// leaves no gap that paging back would skip. At most 20 pages a time.
    /// Each page settles what it can as it is stored (`Storage.reconcile`);
    /// once the history is whole back to where this fetch reached, someone
    /// else's payments it should hold and does not never arrived
    /// (`Storage.markNotArrived`).
    public func refreshPaymentHistory() async throws {
        let stored = try storage.highestMessageID() ?? 0
        let newestStored = try storage.newestPaymentTimestamp()
        var before: Int64?
        for _ in 0..<20 {
            let page = try await fetchPaymentPage(before: before)
            let oldest = page.map(\.ts).min()
            guard page.count >= Int(Self.paymentPageSize), let newestStored, let oldest, oldest > newestStored else {
                // A short page is the start of the history; else it is whole from the oldest row fetched.
                let reached = page.count < Int(Self.paymentPageSize) ? 0 : oldest ?? before ?? 0
                try storage.markNotArrived(storedThrough: money.judgedThrough, since: reached)
                money.judgedThrough = max(money.judgedThrough, stored)
                return
            }
            before = oldest
        }
    }

    /// How far back the history is fetched for a send of ours the server
    /// may have settled without telling this device (stuck pending, say,
    /// from before #26): 30 days, 10 pages at most.
    static let openSendReach: TimeInterval = 30 * 24 * 60 * 60
    static let openSendPages = 10

    /// Pages back through the history until it reaches the oldest send of
    /// ours still open, so `Storage.reconcile` can settle it.
    private func fetchBackToOpenSends() async throws {
        let since = Date.now.addingTimeInterval(-Self.openSendReach).millisecondsSince1970
        for _ in 0..<Self.openSendPages {
            guard let open = try storage.oldestOpenSend(since: since), let oldest = try storage.oldestPaymentTimestamp(),
                  oldest > open, try await fetchOlderPaymentHistory() >= Int(Self.paymentPageSize) else { return }
        }
    }

    /// One page at a time: a fetch waits for the one on its way (the
    /// server's answer names no request).
    private func fetchPaymentPage(before: Int64?) async throws -> [PaymentRecord] {
        try await poll(timeout: .seconds(30), failure: .serverTimedOut) { money.awaitingPayments ? nil : () }
        guard transport != nil else { throw Failure.notConnected }
        money.awaitingPayments = true
        money.paymentPage = nil
        defer {
            money.awaitingPayments = false
            money.paymentPage = nil
            // The next fetch may be waiting for this one.
            wakeWaiters()
        }
        // The newest page starts past any time, not at this Mac's clock: one
        // behind the server's would leave out its newest rows (and mark the
        // payments they confirm not received).
        let since = before.map { UInt64(max($0 - 1, 0)) } ?? UInt64(Int64.max)
        try await run { time, state in
            try Sphinxrs.fetchPayments(
                seed: seed, uniqueTime: time, state: state, since: since, limit: Self.paymentPageSize,
                scid: nil, remoteOnly: false, minMsat: 0, reverse: true
            )
        }
        return try await poll(timeout: .seconds(15), failure: .serverTimedOut) { money.paymentPage }
    }

    public static let paymentPageSize: UInt32 = 50

    /// Makes an invoice to receive `amountMsat`, as the official apps do:
    /// the server's Lightning node makes it (`request_invoice`) and credits
    /// this account when it is paid, so it is paid even while Peel is
    /// closed. The payment shows only as a balance change and a row in the
    /// server's history, which marks the invoice paid (see
    /// `checkOpenInvoices`). An amount is required.
    public func createInvoice(amountMsat: UInt64, memo: String = "") async throws -> InvoiceRecord {
        try await serverInvoice(amountMsat: amountMsat, memo: memo, chat: nil)
    }

    /// Made for an app (`wallet`): the invoice keeps its connection and app.
    func serverInvoice(
        amountMsat: UInt64, memo: String, chat: String?, wallet: WalletTag? = nil
    ) async throws -> InvoiceRecord {
        guard amountMsat > 0 else { throw Failure.invalidAmount }
        guard isRegistered, transport != nil, let servers = try ownKeys()?.servers, !servers.isEmpty else {
            throw Failure.notConnected
        }
        let memo = memo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard memo.utf8.count <= 300 else { throw Failure.memoTooLong }
        // The server's answer names no request, so one at a time: wait for
        // the one on its way, as a history page does.
        try await poll(timeout: .seconds(30), failure: .serverTimedOut) { money.awaitingInvoice ? nil : () }
        money.awaitingInvoice = true
        money.answeredInvoice = nil
        defer {
            money.awaitingInvoice = false
            money.answeredInvoice = nil
            wakeWaiters()
        }
        try await run { time, state in
            try Sphinxrs.requestInvoice(seed: seed, uniqueTime: time, state: state, amtMsat: amountMsat, description: memo)
        }
        // The server sends nothing back when it cannot make one (no Lightning
        // node). A late answer to an earlier request that differs is dropped.
        let invoice = try await poll(timeout: .seconds(30), failure: .noInvoiceFromServer) { () -> Invoice? in
            guard let bolt11 = money.answeredInvoice else { return nil }
            money.answeredInvoice = nil
            return try? Self.checkServerInvoice(bolt11, amountMsat: amountMsat, memo: memo, servers: servers)
        }
        let record = InvoiceRecord(
            paymentHash: invoice.paymentHash, incoming: true, bolt11: invoice.bolt11,
            amountMsat: Int64(clamping: amountMsat), memo: invoice.memo, payee: invoice.payee,
            createdAt: Date().millisecondsSince1970, expiresAt: invoice.expiresAt?.millisecondsSince1970,
            status: .open, chat: chat, connection: wallet?.connection, app: wallet?.app
        )
        _ = try storage.apply(Storage.Commit(invoices: [record]))
        return record
    }

    /// The server's answer to `request_invoice`, checked against what was
    /// asked: its node is the payee (one of `servers`, the LSP's keys), for
    /// exactly the amount and memo, and not expired. Refuses a late answer
    /// to an earlier request that differs.
    static func checkServerInvoice(
        _ bolt11: String, amountMsat: UInt64, memo: String, servers: [String], now: Date = .now
    ) throws -> Invoice {
        let invoice = try Invoice(bolt11)
        guard servers.contains(invoice.payee), invoice.amountMsat == amountMsat, invoice.memo == memo,
              !invoice.isExpired(now: now) else {
            throw Failure.invoiceMismatch
        }
        return invoice
    }

    /// This account's pubkey, from the contact info the core reports
    /// (`pubkey_lsp_scid`), and its server's node keys (`Storage.lspKeys`):
    /// not the contact info's, which is the key put in route hints and can
    /// be one the LSP used before it moved. Nil before registering.
    private nonisolated func ownKeys() throws -> (pubkey: String, servers: [String])? {
        guard let pubkey = try storage.value(for: .contactInfo).flatMap(Self.contactInfoParts)?[0] else { return nil }
        return (pubkey, try storage.lspKeys())
    }

    /// `pubkey_lsp_scid` split in three, or nil when it is not that
    /// (`ContactCode.contactInfo`, which also lower-cases it).
    static func contactInfoParts(_ contactInfo: String) -> [String]? {
        ContactCode.contactInfo(contactInfo).map { $0.split(separator: "_").map(String.init) }
    }

    /// Brings what this account believes about its money in line with the
    /// server's payment history (`refreshPaymentHistory`, which commits each
    /// page through `Storage.reconcile`): payments to invoices made here,
    /// which arrive only as a balance change and a history row; someone
    /// else's payments, told only once their sats are in the history and
    /// marked not arrived when they never are (payments review F2); and our
    /// own sends left pending, settled or failed by their rows, reaching
    /// back for them (`fetchBackToOpenSends`). On coming online, as Peel
    /// may have been closed meanwhile; when the balance goes up; when
    /// someone's payment comes. One at a time; a call during one runs it
    /// again after. Stopped by `disconnect`.
    func reconcileInBackground() {
        guard !closed else { return }
        money.needsReconcile = true
        guard money.reconcile == nil else { return }
        money.reconcile = Self.background { [weak self] in await self?.reconcilePayments() }
    }

    /// How many times a check is tried, and how long it waits between tries,
    /// before the person is told: one slow answer is not worth a notice.
    static let reconcileAttempts = 3
    static let reconcileRetryDelay: Duration = .seconds(10)

    private func reconcilePayments() async {
        while money.needsReconcile, !Task.isCancelled {
            money.needsReconcile = false
            var failure: Error?
            for attempt in 0..<Self.reconcileAttempts where !Task.isCancelled {
                if attempt > 0 { try? await Task.sleep(for: Self.reconcileRetryDelay) }
                do {
                    try await refreshPaymentHistory()
                    try await fetchBackToOpenSends()
                    failure = nil
                    break
                } catch {
                    failure = error
                }
            }
            if Task.isCancelled { break }
            if let failure {
                money.checkFailed = true
                emit.yield(.serverCheckError("checking payments with the server: \(PeelError.readable(failure))"))
                break
            }
            // The server answered: any earlier notice about it is stale.
            if money.checkFailed {
                money.checkFailed = false
                emit.yield(.serverCheckRecovered)
            }
        }
        // A cancelled check has already been replaced or stopped.
        if !Task.isCancelled { money.reconcile = nil }
    }

    /// Asks a contact for sats in their chat (type 2), with an invoice the
    /// server makes for this account, as the official apps do. Returns the
    /// invoice; the message's delivery is reported as for `sendText`.
    @discardableResult
    public func requestPayment(from pubkey: String, amountMsat: UInt64, memo: String = "") async throws -> InvoiceRecord {
        guard tribes[pubkey] == nil else { throw Failure.requestToTribe }
        guard Self.isPerson(pubkey, in: state) == true else { throw Failure.notAContact }
        let record = try await serverInvoice(amountMsat: amountMsat, memo: memo, chat: pubkey)
        let body = try Self.json(["content": record.memo, "invoice": record.bolt11])
        try await deliver(body: body, to: pubkey, type: MessageType.invoice, replacing: nil)
        return record
    }

    /// Pays a pasted invoice. Refuses one that is expired, names no amount,
    /// is this account's own, was paid before (here, or by any device the
    /// server's history shows) or is being paid; over the balance less a
    /// fee reserve; and over the confirmation threshold unless confirmed.
    /// The payment is recorded as pending before anything is published, and
    /// stays so, never to be paid again, until the server says how it went.
    @discardableResult
    public func payInvoice(_ bolt11: String, confirmedMsat: UInt64? = nil) async throws -> InvoiceRecord {
        try await pay(Invoice(bolt11), chat: nil, confirmation: .threshold(confirmedMsat))
    }

    /// Pays someone's payment request in their chat. When the invoice pays
    /// them, the payment carries the type 3 message that tells their app,
    /// as the official apps do; otherwise it pays the invoice as pasted.
    @discardableResult
    public func payRequest(messageID: Int64, confirmedMsat: UInt64? = nil) async throws -> InvoiceRecord {
        guard let message = try storage.message(id: messageID), message.type == MessageType.invoice, !message.fromMe,
              let bolt11 = BodyFields.decode(message.body)?.invoice else {
            throw Failure.notAPaymentRequest
        }
        return try await pay(Invoice(bolt11), chat: message.chat, confirmation: .threshold(confirmedMsat))
    }

    /// What stops paying this invoice from here, as paying it checks (the
    /// confirmation threshold aside): no amount, expired, this account's
    /// own, pending or paid (here or, by the history, from another device),
    /// or more than the balance (less what is waiting for people to come
    /// online) less the fee reserve. Nil when nothing does.
    /// Reads only storage, so an app can ask before offering Pay.
    public nonisolated func invoiceProblem(_ invoice: Invoice) throws -> Failure? {
        guard invoice.amountMsat > 0 else { return .invoiceWithoutAmount }
        guard !invoice.isExpired() else { return .invoiceExpired }
        let keys = try ownKeys()
        if invoice.payee == keys?.pubkey { return .ownInvoice }
        switch try storage.paidState(paymentHash: invoice.paymentHash) {
        case .own?: return .ownInvoice
        case .pending?: return .invoicePending
        case .paid?: return .invoiceAlreadyPaid
        case nil: break
        }
        // Our own request, made by our server on another device: paying it
        // would move sats from us to us, or mark it paid with none moved.
        if let keys, keys.servers.contains(invoice.payee),
           try storage.isOurRequest(paymentHash: invoice.paymentHash, signedBy: keys.pubkey) {
            return .ownInvoice
        }
        guard let balance = try storage.spendableMsat() else { return .balanceUnknown }
        let (needed, overflow) = invoice.amountMsat.addingReportingOverflow(Self.feeReserveMsat(for: invoice.amountMsat))
        return overflow || needed > balance ? .insufficientBalance : nil
    }

    /// An app's (`wallet`) is paid unasked: the person's threshold is not
    /// asked, its connection's budget is, in the commit (`WalletTag.budget`).
    func pay(
        _ invoice: Invoice, chat: String?, confirmation: Confirmation, wallet: WalletTag? = nil
    ) async throws -> InvoiceRecord {
        let hash = invoice.paymentHash
        if let problem = try invoiceProblem(invoice) { throw problem }
        // The balance and fee reserve are `invoiceProblem`'s; this asks the threshold.
        try checkPayment(invoice.amountMsat, confirmation)
        guard transport != nil else { throw Failure.notConnected }
        guard money.sendsInFlight.insert(hash).inserted else { throw Failure.invoicePending }
        defer { money.sendsInFlight.remove(hash) }

        let toContact = chat.map { invoice.payee == $0 && Self.isPerson($0, in: state) == true } ?? false
        var time = clock.next()
        let result: RunReturn
        if toContact {
            result = try Sphinxrs.payContactInvoice(
                seed: seed, uniqueTime: time, state: StateCodec.encode(state), bolt11: invoice.bolt11,
                myAlias: alias, myImg: photoURL, isTribe: false
            )
        } else if try ownKeys()?.servers.contains(invoice.payee) == true {
            // Made by our own server's node (`request_invoice`, as Receive and
            // requests in a chat are): the server moves the sats between its
            // accounts (`pay_local_invoice`). An onion ending at its own node
            // it refuses ("expected a forwarded onion").
            result = try Sphinxrs.pay(seed: seed, uniqueTime: time, state: StateCodec.encode(state), bolt11: invoice.bolt11)
        } else {
            do {
                result = try Sphinxrs.payInvoice(
                    seed: seed, uniqueTime: time, state: StateCodec.encode(state), bolt11: invoice.bolt11,
                    overpayMsat: invoice.amountMsat
                )
            } catch where invoice.hopHints.isEmpty {
                // No route this account can build: the server pays it (its
                // own node finds the route), as the official apps fall back.
                time = clock.next()
                result = try Sphinxrs.pay(seed: seed, uniqueTime: time, state: StateCodec.encode(state), bolt11: invoice.bolt11)
            }
        }
        guard let tag = (result.msgs.first { $0.paymentHash == hash } ?? result.msgs.first)?.tag else {
            throw Failure.coreReturnedNothing("tag for the payment")
        }
        let record = InvoiceRecord(
            paymentHash: hash, incoming: false, bolt11: invoice.bolt11, amountMsat: Int64(clamping: invoice.amountMsat),
            memo: invoice.memo, payee: invoice.payee, createdAt: Date().millisecondsSince1970,
            expiresAt: invoice.expiresAt?.millisecondsSince1970, status: .pending, tag: tag, chat: chat,
            connection: wallet?.connection, app: wallet?.app
        )
        // Written with the state before publishing; refused (and nothing
        // published) if the invoice is already being paid or paid, or an
        // app's would take its connection over budget.
        let budget = wallet?.budget.map { (wallet!.connection, invoice.amountMsat, $0) }
        switch try await commitAndPublish(result, time: time, invoices: [record], walletBudget: budget) {
        case .all:
            break
        case .none:
            // Nothing moved, so it is failed now rather than refused as
            // pending for `unrecordedPaymentTimeout`, and can be paid again.
            try storage.setStatus(.failed, tag: tag, error: "not connected")
            emit.yield(.sendStatus(tag: tag, status: Message.Delivery.failed.rawValue))
            throw Failure.notConnected
        case .unknown(let error):
            let message = Self.mayHaveGone(error)
            if let chat { emit.yield(.conversationError(chat: chat, message: message, transient: true)) } else { emit.yield(.coreError(message)) }
        }
        return record
    }

    /// A payment request's invoice, from its JSON; nil when it cannot be read.
    static func requestInvoice(_ body: String?) -> Invoice? {
        BodyFields.decode(body)?.invoice.flatMap { try? Invoice($0) }
    }

    /// Whether the bindings would split this JSON into type 34 fragments
    /// (`should_chunk_for_send` in `sphinx-ffi/src/chunk.rs`): each fragment
    /// carries the whole amount, so a payment must never be split. The same
    /// sum, with a margin.
    static func wouldBeSplit(_ body: String, alias: String, photoURL: String) -> Bool {
        // chunk.rs: MAX_MSG_LEN, FIXED_PROTOCOL_OVERHEAD_BYTES, ROUTE_HINT_OVERHEAD_ALLOWANCE_BYTES.
        let maxMessage = 869, protocolOverhead = 250, routeHint = 50, margin = 32
        struct Sender: Encodable { let alias: String; let img: String }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        // Two strings always encode.
        let sender = try! encoder.encode(Sender(alias: alias, img: photoURL)).count
        return body.utf8.count + margin > maxMessage - protocolOverhead - routeHint - sender
    }

    /// A payment's body and photo URL as they fit in one message: without the
    /// time-zone offset, then without the photo, rather than not at all. The
    /// photo only decorates the payment, and the official apps (like Peel)
    /// keep a contact's photo when a message comes without one. What still
    /// does not fit is the name's fault when it would not fit alone, else the note's.
    static func fittingPayment(_ body: String, alias: String, photoURL: String) throws -> (String, String) {
        guard wouldBeSplit(body, alias: alias, photoURL: photoURL) else { return (body, photoURL) }
        let body = try TimeZoneOffset.setting(nil, in: body)
        if !wouldBeSplit(body, alias: alias, photoURL: photoURL) { return (body, photoURL) }
        if !wouldBeSplit(body, alias: alias, photoURL: "") { return (body, "") }
        throw wouldBeSplit("{}", alias: alias, photoURL: "") ? Failure.nameTooLong : Failure.noteTooLong
    }
}
