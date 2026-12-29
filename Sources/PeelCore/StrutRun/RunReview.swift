import Foundation

/// A request read, checked and waiting for the person: everything the
/// screen shows, made from the signed action and the values that will be
/// signed, never from the link. What it shows is what `sign` signs.
public struct RunReview: Sendable, Equatable, Identifiable {
    public struct Value: Sendable, Equatable, Identifiable {
        let name: String
        public let label: String
        public let text: String
        public var id: String { name }
    }

    /// A payment, read from the invoice itself.
    public struct Payment: Sendable, Equatable {
        public let amountMsat: UInt64
        public let payee: String
    }

    /// Too little left for the server to pick it up.
    public static let margin: TimeInterval = 30

    public let link: RunApprovalLink
    /// The server's own name, which is in what is signed.
    public var server: String { link.server }
    /// What it is called on this Mac.
    public var name: String?
    /// The server as the person knows it, with the name that is signed when that is another.
    public var shownServer: String {
        guard let name, name != server else { return server }
        return "\(name) (\(server))"
    }
    public let title: String
    public let values: [Value]
    /// What the action does, in its author's words (`RunAction.effects`).
    public let effects: [String]
    /// Who signed the action, as their permission names them.
    public let signer: String
    public let payment: Payment?
    /// When it stops being good for anything, approved or not.
    public let expires: Date

    /// The request before it is signed, and the permission it is signed under.
    let content: SignedJSON
    let permission: RunPermission
    let key: Data

    public var id: String { "\(link.server)/\(link.proposal)" }

    /// Reads the request `link` names from `store` and checks all of it: the
    /// action's signature, permission and hash, its values against their
    /// limits, and this Peel's own permission (`key` is its approval key).
    /// `fetch` is the store's `get`.
    static func load(
        _ link: RunApprovalLink, store: RunStore, key: Data?, now: @Sendable () -> Date = { Date() },
        fetch: @Sendable (String) async throws(RunProblem) -> Data?
    ) async throws(RunProblem) -> RunReview {
        guard let key else { throw .noKey }
        guard let permission = store.runPermission, let trust = store.trust else { throw .noPermission }
        guard !store.hasApproved(link.server, link.proposal) else { throw .alreadyApproved }
        // This Peel's own permission first: without one nothing is fetched.
        try store.check(permission, key: key, now: now())
        guard permission.covers(server: link.server) else { throw .permissionForOtherServer }

        guard let draft = try await fetch(link.key) else { throw .noRequest }
        guard let proposal = try? Proposal(draft), proposal.id == link.proposal else { throw .unreadable }
        do { try proposal.times.check(at: now()) } catch { throw error == .expired ? .ranOut : .unreadable }

        guard let signed = try await fetch("servers/\(link.server)/workflows/\(proposal.workflow).json") else { throw .noRequest }
        let start = now()
        let author = try RunAuthored(signed, name: proposal.workflow, server: link.server, trust: trust, now: start)
        let action = author.action
        guard action.hash == proposal.workflowHash else { throw .actionChanged }

        guard permission.allows(action.level) else { throw .onlyLook }
        guard permission.covers(workflow: action.name) else { throw .actionNotAllowed }
        let values = try action.values(proposal.input)
        let payment = try payment(in: values, action: action, now: start)
        // An invoice is the one amount Peel can read for itself. The runner
        // holds every step to every limit, whatever Peel made of it.
        if let payment, let most = permission.limit("sats") {
            let (cap, past) = UInt64(most).multipliedReportingOverflow(by: 1000)
            guard past || payment.amountMsat <= cap else { throw .tooMuch }
        }
        // Exactly the proposal's id and times: two people who approve the same
        // one still cause one run.
        let content = BaklavaAction.content(
            under: permission.grant, place: link.server, type: RunSigned.Kind.request.rawValue, id: proposal.id,
            from: proposal.times.from, until: proposal.times.until, body: proposal.body
        )
        // With room for the signature: nobody is asked to sign what no server would read.
        let sent = BaklavaAction.sent(content, signed: BaklavaSignatures(by: key, Data(count: 64)), under: permission.grant)
        guard sent.isMessage, sent.canonical.count <= SignedJSON.maxMessage else { throw .unreadable }
        return RunReview(
            link: link, title: action.title(with: values), values: values,
            effects: action.effects, signer: author.who, payment: payment,
            expires: min(proposal.times.end, permission.expires, author.expires),
            content: content, permission: permission, key: key
        )
    }

    /// The invoice an action that pays one would pay. Any value that starts
    /// as an invoice does is read as one, so it is never shown as text alone.
    private static func payment(in values: [Value], action: RunAction, now: Date) throws(RunProblem) -> Payment? {
        let invoices = values.filter { $0.text.lowercased().wholeMatch(of: /ln(bcrt|bc|tbs|tb)[0-9].*/) != nil }
        guard !invoices.isEmpty || action.steps.contains("cln/pay") else { return nil }
        guard invoices.count == 1, let invoice = try? Invoice(invoices[0].text), invoice.amountMsat > 0,
              !invoice.isExpired(now: now) else { throw .badInvoice }
        return Payment(amountMsat: invoice.amountMsat, payee: invoice.payee)
    }

    /// Whether there is time left to approve it.
    public func canApprove(at now: Date = Date()) -> Bool { expires.timeIntervalSince(now) > Self.margin }

    /// Asks for the person through `keeper`, then signs the request; nothing
    /// is signed when they cancel, or took too long. `reason` finishes the
    /// system's "Peel is trying to …".
    public func sign(with keeper: any ApprovalKeeper, now: @escaping @Sendable () -> Date = { Date() }) async throws -> SignedRequest {
        guard canApprove(at: now()) else { throw RunProblem.ranOut }
        let signature = try await keeper.sign(
            Baklava.message("action", content), reason: String(localized: "approve “\(title)” on \(shownServer)", table: "Shared")
        ) { [self] key in
            // The key its permission names, and still in time, after the prompt.
            guard key == self.key else { throw RunProblem.permissionForOtherKey }
            guard canApprove(at: now()) else { throw RunProblem.ranOut }
        }
        let sent = BaklavaAction.sent(content, signed: BaklavaSignatures(by: key, signature), under: permission.grant)
        return SignedRequest(key: "servers/\(server)/requests/\(link.proposal).json", data: sent.canonical)
    }

    /// RFC 3339 in UTC, whole seconds, rounded down: never past what it was made from.
    static func text(_ date: Date) -> String {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)).formatted(.iso8601)
    }
}

/// An action as the store holds it, once an author the organization trusts
/// is seen to have signed it for `server` under its own name.
struct RunAuthored: Sendable {
    let action: RunAction
    let who: String
    let expires: Date

    init(_ data: Data, name: String, server: String, trust: BaklavaTrust, now: Date) throws(RunProblem) {
        guard let signed = try? RunSigned(data) else { throw .unreadable }
        do {
            try signed.check(.workflow, server: server, trust: trust, now: now)
        } catch {
            switch error {
            case .expired: throw .actionExpired
            case .wrongPlace: throw .actionForOtherServer
            default: throw .actionNotTrusted
            }
        }
        guard signed.permission.allows(.author), signed.permission.covers(server: server),
              signed.permission.covers(workflow: name) else { throw .actionNotTrusted }
        guard let action = try? RunAction(signed.action.body), action.name == name else { throw .unreadable }
        (self.action, who, expires) = (action, signed.permission.who, signed.expires)
    }
}

/// An approved request, signed: sent as it is, and again as it is when the
/// store did not answer, so one approval is one request.
public struct SignedRequest: Sendable, Equatable {
    let key: String
    let data: Data
}

/// A draft request in the store. Nobody signs one: it is only what someone
/// would like approved.
private struct Proposal {
    let id: String
    let workflow: String
    let workflowHash: String
    let input: SignedJSON
    let times: BaklavaTimes

    init(_ data: Data) throws {
        var fields = try SignedFields(SignedJSON(data))
        id = try fields.hex("id", bytes: 16)
        workflow = try fields.string("workflow")
        guard RunNames.isName(workflow) else { throw SignedJSON.Unreadable() }
        workflowHash = try fields.hex("workflow_hash", bytes: 32)
        input = try fields.value("input")
        times = try BaklavaTimes(&fields)
        try fields.done()
        guard times.until - times.from <= RunSigned.Kind.request.most else { throw SignedJSON.Unreadable() }
    }

    var body: SignedJSON {
        .object(["workflow": .string(workflow), "workflow_hash": .string(workflowHash), "input": input])
    }
}
