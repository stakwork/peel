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

    /// How long a review, and so what is signed from it, may last.
    static let lifetime: TimeInterval = 600
    /// Too little left for the server to pick it up.
    public static let margin: TimeInterval = 30

    public let link: RunApprovalLink
    public var server: String { link.server }
    public let title: String
    public let values: [Value]
    /// What the action does, in its author's words (`RunAction.effects`).
    public let effects: [String]
    /// Who signed the action, as their permission names them.
    public let signer: String
    public let payment: Payment?
    /// When it stops being good for anything, approved or not.
    public let expires: Date

    let workflow: String
    let workflowHash: String
    let input: SignedJSON
    let chain: RunChain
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
        guard link.store == store.url else { throw .unknownStore(Seller.host(of: link.store) ?? "") }
        guard let key else { throw .noKey }
        guard let chain = store.chain, let policy = store.policy else { throw .noPermission }
        guard !store.hasApproved(link.server, link.proposal) else { throw .alreadyApproved }
        // This Peel's own permission first: without one nothing is fetched.
        try store.check(chain, key: key, now: now())
        guard chain.covers(server: link.server) else { throw .permissionForOtherServer }

        guard let draft = try await fetch("servers/\(link.server)/proposals/\(link.proposal).json") else { throw .noRequest }
        guard let proposal = try? Proposal(draft), proposal.id == link.proposal else { throw .unreadable }
        guard proposal.expires > now() else { throw .ranOut }

        guard let signed = try await fetch("servers/\(link.server)/workflows/\(proposal.workflow).json") else { throw .noRequest }
        let start = now()
        guard let envelope = try? RunEnvelope(signed), envelope.kind == "workflow" else { throw .unreadable }
        guard envelope.server == link.server else { throw .actionForOtherServer }
        do {
            try envelope.chain.verify(organization: store.organization, policy: policy, now: start)
        } catch {
            throw error == .expired ? .actionExpired : .actionNotTrusted
        }
        guard envelope.isSigned, envelope.chain.allows(.author), envelope.chain.covers(server: link.server),
              envelope.chain.covers(workflow: proposal.workflow) else { throw .actionNotTrusted }
        guard let action = try? RunAction(envelope.payload), action.name == proposal.workflow else { throw .unreadable }
        guard action.hash == proposal.workflowHash else { throw .actionChanged }

        guard chain.allows(action.level) else { throw .onlyLook }
        guard chain.covers(workflow: action.name) else { throw .actionNotAllowed }
        let values = try action.values(proposal.input)
        let payment = try payment(in: values, action: action, now: start)
        // An invoice is the one amount Peel can read for itself. The runner
        // holds every step to every limit, whatever Peel made of it.
        if let payment, let most = chain.limit("sats") {
            let (cap, past) = UInt64(most).multipliedReportingOverflow(by: 1000)
            guard past || payment.amountMsat <= cap else { throw .tooMuch }
        }
        return RunReview(
            link: link, title: action.title(with: values), values: values,
            effects: action.effects, signer: envelope.chain.blocks.last?.who ?? "", payment: payment,
            expires: min(start.addingTimeInterval(lifetime), proposal.expires, chain.expires, envelope.chain.expires),
            workflow: action.name, workflowHash: action.hash, input: proposal.input, chain: chain, key: key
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
        let issued = now()
        guard canApprove(at: issued) else { throw RunProblem.ranOut }
        // The proposal's own id: its request and result are found under it, and
        // two people who approve the same one still cause one run.
        let id = link.proposal
        let payload = SignedJSON.object([
            "id": .string(id), "workflow": .string(workflow), "workflow_hash": .string(workflowHash), "input": input,
            "iat": .string(Self.text(issued)), "exp": .string(Self.text(expires)),
        ])
        let message = RunEnvelope.signingBytes(kind: "request", server: server, payload: payload, chain: chain.json)
        let signature = try await keeper.sign(
            message, reason: String(localized: "approve “\(title)” on \(server)", table: "Shared")
        ) { [self] key in
            // The key its permission names, and still in time, after the prompt.
            guard key == self.key else { throw RunProblem.permissionForOtherKey }
            guard canApprove(at: now()) else { throw RunProblem.ranOut }
        }
        let envelope = RunEnvelope(kind: "request", server: server, payload: payload, chain: chain, signature: signature)
        return SignedRequest(key: "servers/\(server)/requests/\(id).json", data: envelope.data)
    }

    /// RFC 3339 in UTC, whole seconds, rounded down: never past what it was made from.
    static func text(_ date: Date) -> String {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)).formatted(.iso8601)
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
    let expires: Date

    init(_ data: Data) throws {
        var fields = try SignedFields(SignedJSON(data))
        id = try fields.hex("id", bytes: 16)
        workflow = try fields.string("workflow")
        guard RunNames.isName(workflow) else { throw SignedJSON.Unreadable() }
        workflowHash = try fields.hex("workflow_hash", bytes: 32)
        input = try fields.value("input")
        let issued = try fields.date("iat")
        expires = try fields.date("exp")
        try fields.done()
        guard expires > issued else { throw SignedJSON.Unreadable() }
    }
}
