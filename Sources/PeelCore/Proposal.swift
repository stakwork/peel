import Foundation

// A strut proposal (strut's plans/proposals.md, specs/API.md §12): a tool
// call an agent made that a person must approve. strut records it and runs
// nothing; the person's accept runs the step in code. Peel shows one as a
// card in the agent chat: Peel's own strut's, which the bridge relays as an
// `approve` device request (`proposal:<id>`, `DeviceActions`), and, on the
// Mac, the person's own pending ones on each linked box, read and decided
// there with the member's own token (`StrutProposalClient`). In a tribe a
// linked box's Jamie names the proposal in its post's metadata
// (`StrutProposals`, docs/box-proposals.md): its card is under that post,
// read from the box's strut and decided there with the member's own token,
// never by a reply. The record is strut's; every word in it was written by
// a model or another host, so it is read bounded and cleaned, and nothing
// in it is acted on but by the person's click.

/// strut's record of one proposal, as Peel reads it.
public struct ProposalRecord: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case pending
        /// Briefly, while the step runs after an accept.
        case accepted
        case rejected
        case applied
        /// The step ran and failed; strut lets it be accepted again.
        case failed

        /// Nothing more will happen to it.
        public var isFinal: Bool { self == .rejected || self == .applied || self == .failed }
    }

    /// Who proposed it.
    public struct By: Codable, Sendable, Equatable {
        public var workflow: String
        public var runId: String
        /// The person a run spoke for (a box's member, by their actor
        /// there): only their own token may decide it.
        public var actor: String?
        /// The thread the work belongs to (strut's conversation id): on a
        /// box, a tribe's card is the record only when it is the one its
        /// post names (`TribePost.conversation`). Nil on a record from
        /// before strut kept it, or one Peel could not read.
        public var conversation: String?

        public init(workflow: String, runId: String, actor: String? = nil, conversation: String? = nil) {
            self.workflow = workflow
            self.runId = runId
            self.actor = actor
            self.conversation = conversation
        }
    }



    public struct Decision: Codable, Sendable, Equatable {
        public var accepted: Bool
        public var by: String?
        public var at: Date?
        /// A reject's reason, when one was given.
        public var reason: String?

        public init(accepted: Bool, by: String? = nil, at: Date? = nil, reason: String? = nil) {
            self.accepted = accepted
            self.by = by
            self.at = at
            self.reason = reason
        }
    }

    /// How the step went once accepted.
    public struct Outcome: Codable, Sendable, Equatable {
        public var error: String?
        public var at: Date?

        public init(error: String? = nil, at: Date? = nil) {
            self.error = error
            self.at = at
        }
    }

    public var id: String
    /// The registry step type: `package/install`, `graph/create-node`.
    public var step: String
    public var title: String
    /// What the step read at proposal time, plain text with its lines.
    public var summary: String?
    /// The model's reason, in its own words: shown apart, never as a fact.
    public var rationale: String?
    /// The card as strut computed it; nil on a record from before strut#404,
    /// drawn from the title, the summary and the input instead (`shownCard`).
    public var card: ProposalCard?
    public var status: Status
    public var createdAt: Date?
    public var by: By
    public var decision: Decision?
    public var result: Outcome?
    /// What will run, as the step's schema parsed it; nil when it is more
    /// than Peel keeps of one (`inputCut`), or the record had none.
    public var input: JSONValue?
    /// Who may accept it, as strut copied it from the step (`approver`):
    /// "admin", only an admin of that strut (a linked Peel admin accepts with
    /// a fresh proposal-bound Sphinx signature; anyone else gets
    /// `admin_required:` and may still reject). Kept as strut's word, so a
    /// later one never makes a kept record unreadable. Nil for whoever may
    /// decide it.
    public var approver: String?
    /// Whether `input` was left out for its size.
    public var inputCut = false
    /// The record has a `card` this Peel cannot read (another version, no
    /// title): the input stands in, and the card is never accepted by a
    /// key, since what it warned of cannot be seen.
    public var cardUnreadable = false

    /// The most of an input kept, as JSON: a Concept's docs fit; a dump does not.
    public static let maxInputBytes = 64 * 1024

    public init(
        id: String, step: String, title: String, summary: String? = nil, rationale: String? = nil,
        card: ProposalCard? = nil, status: Status, createdAt: Date? = nil, by: By, decision: Decision? = nil,
        result: Outcome? = nil, input: JSONValue? = nil, approver: String? = nil, inputCut: Bool = false, cardUnreadable: Bool = false
    ) {
        self.id = id
        self.step = step
        self.title = title
        self.summary = summary
        self.rationale = rationale
        self.card = card
        self.status = status
        self.createdAt = createdAt
        self.by = by
        self.decision = decision
        self.result = result
        self.input = input
        self.approver = approver
        self.inputCut = inputCut
        self.cardUnreadable = cardUnreadable
    }

    /// Whether only an admin of its strut accepts it (`approver: "admin"`):
    /// a non-admin sees Reject alone, while a linked admin signs a fresh
    /// proposal challenge on Accept.
    public var onlyAdminAccepts: Bool { approver == "admin" }

    /// The step that hands a request to a linked server's Jamie
    /// (`strut/run-workflow`), whose card the Mac words itself
    /// (`DeviceActions.peerCall`) and whose yes is when that server may
    /// propose something of its own.
    public static let handOffStep = "strut/run-workflow"

    /// strut's id form: 1 to 64 of base64url's characters (`src/proposals.ts`).
    public static func isID(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) != nil
    }

    /// A host's own conversation (`host/<host>/…`, strut's `hostOfSession`),
    /// in strut's id form (`AgentArtifact.Handle.isID`): where a box's Jamie
    /// runs a turn from a tribe. A person's own threads (`<actor>/…`, their
    /// Jamie app's chats) are never one.
    public static func isHostConversation(_ id: String) -> Bool {
        AgentArtifact.Handle.isID(id) && id.hasPrefix("host/") && id.split(separator: "/").count >= 3
    }

    /// The record as strut answers `GET /proposals/:id` (or lists one), read
    /// bounded: an id, step, title, status and `by` it must have, in the
    /// shapes strut gives them; a status Peel does not know is refused
    /// rather than guessed; every text cleaned; unknown keys ignored.
    public init(strut data: Data) throws {
        guard case .object(let fields)? = JSONValue(data: data) else { throw PeelError("strut's proposal is not a record.") }
        try self.init(strut: fields)
    }

    /// Whether it hands a request to a linked server's Jamie (`handOffStep`):
    /// its card is the Mac's own (`DeviceActions.peerCall`), never the generic one.
    public var isHandOff: Bool { step == Self.handOffStep }

    init(strut fields: [String: JSONValue]) throws {
        guard let id = fields["id"]?.string, Self.isID(id) else { throw PeelError("strut's proposal has no id.") }
        guard let step = fields["step"]?.string.map({ TextLine.clean($0, max: 128) }), !step.isEmpty else {
            throw PeelError("strut's proposal names no step.")
        }
        guard let status = fields["status"]?.string.flatMap(Status.init(rawValue:)) else {
            throw PeelError("strut's proposal has a status Peel does not know.")
        }
        // Always written by strut; read leniently, since a record with none names no actor and so is no one's to decide.
        var by: [String: JSONValue] = [:]
        if case .object(let given)? = fields["by"] { by = given }
        let line = { (value: JSONValue?, max: Int) -> String? in
            value?.string.map { TextLine.clean($0, max: max) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let block = { (value: JSONValue?, max: Int) -> String? in
            value?.string.map { TextLine.block($0, max: max) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let when = { (value: JSONValue?) -> Date? in value?.string.flatMap(Date.init(iso8601:)) }
        var decision: Decision?
        if case .object(let decided)? = fields["decision"], let action = decided["action"]?.string, ["accept", "reject"].contains(action) {
            decision = Decision(accepted: action == "accept", by: line(decided["by"], 120), at: when(decided["at"]),
                                reason: block(decided["reason"], 500))
        }
        var result: Outcome?
        if case .object(let ended)? = fields["result"] {
            result = Outcome(error: block(ended["error"], 1000), at: when(ended["at"]))
        }
        var input = fields["input"]
        var inputCut = false
        if let given = input, given != .null {
            if let size = try? given.text.utf8.count, size > Self.maxInputBytes {
                input = nil
                inputCut = true
            }
        } else {
            input = nil
        }
        let card = fields["card"].flatMap(ProposalCard.init(strut:))
        let cardGiven = fields["card"].map { $0 != .null } ?? false
        // Compared whole with a post's, so read only in strut's own form, never cleaned into another.
        let conversation = by["conversation"]?.string.flatMap { AgentArtifact.Handle.isID($0) ? $0 : nil }
        self.init(
            id: id, step: step, title: line(fields["title"], 200) ?? step, summary: block(fields["summary"], 4000),
            rationale: block(fields["rationale"], 1000), card: card,
            status: status, createdAt: when(fields["createdAt"]),
            by: By(workflow: line(by["workflow"], 120) ?? "", runId: line(by["runId"], 120) ?? "", actor: line(by["actor"], 120),
                   conversation: conversation),
            decision: decision, result: result, input: input, approver: line(fields["approver"], 40),
            inputCut: inputCut, cardUnreadable: cardGiven && card == nil
        )
    }

    /// Whether it still waits on someone, or runs.
    public var isOpen: Bool { !status.isFinal }

    /// A tribe post's reference to it alone (the stub of strut's
    /// plans/proposal-links.md: id, step, title, status, url): no card and
    /// no input, so its card is the box's strut's to give.
    public var isStub: Bool { card == nil && !cardUnreadable && input == nil && !inputCut }

    /// Whether this is strut's own record, read from it or listed: strut
    /// writes the run that proposed it, a post never does.
    public var isStrutsRecord: Bool { !by.runId.isEmpty }

    /// The card drawn for it: strut's, else one from the title, the summary
    /// and the input, as strut builds a generic one; never whole when strut's
    /// card could not be read.
    public var shownCard: ProposalCard {
        card ?? ProposalCard.generic(title: title, summary: summary, input: input, cut: inputCut || cardUnreadable)
    }

    /// Whether a key may accept it: only a card Peel read whole, with
    /// nothing in it that warns; the rest take a click.
    public var acceptsByKey: Bool { !cardUnreadable && !shownCard.hasDanger }

    /// The input as a person reads it: JSON over lines, keys in order,
    /// capped (`ProposalCard.maxShownInput`); nil when there is none.
    public var inputText: String? {
        guard let input else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(input) else { return nil }
        return TextLine.block(String(decoding: data, as: UTF8.self), max: ProposalCard.maxShownInput)
    }
}

/// What a person decides on, as data a host draws without knowing the step
/// (strut's `src/proposal-card.ts`, version 1): a title, a summary, up to
/// twelve labelled values, the two buttons' words, and whether the fields
/// cover all that will run.
public struct ProposalCard: Codable, Sendable, Equatable {
    public struct Field: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable {
            case text, code, markdown, ref
        }

        public var label: String
        public var value: String
        /// `markdown` and `ref` read as text for now; `code` is monospaced.
        public var kind: Kind
        /// A field whose value is lost or let loose by the step (a delete,
        /// a grant): drawn with a warning tint.
        public var danger: Bool

        public init(label: String, value: String, kind: Kind = .text, danger: Bool = false) {
            self.label = label
            self.value = value
            self.kind = kind
            self.danger = danger
        }

        /// The value as shown: a value cut (`ProposalCard.cutMarker`) ends
        /// in "…", since the card says under its fields whether the whole
        /// input can be opened, and the marker is no link.
        public var shownValue: String {
            guard value.hasSuffix(ProposalCard.cutMarker) else { return value }
            return String(value.dropLast(ProposalCard.cutMarker.count)) + "…"
        }
    }

    public var title: String
    public var summary: String?
    public var fields: [Field]
    /// The buttons' words: "Install" and "Don't install", else Accept and Reject.
    public var accept: String
    public var reject: String
    /// False when the fields leave out part of what will run (a value cut,
    /// a key dropped): the card then offers the whole input, and still Accept.
    public var full: Bool

    /// The version this Peel reads.
    public static let version = 1
    /// strut's caps, which Peel holds a card to whoever made it.
    public static let maxFields = 12
    public static let maxValue = 500
    /// The most of an input shown whole, as text.
    public static let maxShownInput = 20_000
    /// What strut appends to a value it cut.
    public static let cutMarker = "… (see full input)"
    public static let acceptWord = "Accept"
    public static let rejectWord = "Reject"

    public init(title: String, summary: String? = nil, fields: [Field], accept: String = acceptWord, reject: String = rejectWord,
                full: Bool = true) {
        self.title = title
        self.summary = summary
        self.fields = fields
        self.accept = accept
        self.reject = reject
        self.full = full
    }

    /// strut's `card`: nil for another version or shape, so the record's
    /// title, summary and input stand in. Fields that are not a label and a
    /// value are skipped, a kind not known reads as text, extras are ignored.
    init?(strut value: JSONValue) {
        guard case .object(let card) = value, card["v"]?.wholeNumber == UInt64(Self.version),
              let title = card["title"]?.string.map({ TextLine.clean($0, max: 200) }), !title.isEmpty else { return nil }
        var fields: [Field] = []
        if case .array(let given)? = card["fields"] {
            for item in given.prefix(Self.maxFields) {
                guard case .object(let field) = item, let label = field["label"]?.string, let value = field["value"]?.string else { continue }
                fields.append(Field(
                    label: TextLine.clean(label, max: 120), value: TextLine.block(value, max: Self.maxValue),
                    kind: field["kind"]?.string.flatMap(Field.Kind.init(rawValue:)) ?? .text, danger: field["danger"]?.flag ?? false
                ))
            }
        }
        let word = { (value: JSONValue?, fallback: String) -> String in
            let word = value?.string.map { TextLine.clean($0, max: 40) } ?? ""
            return word.isEmpty ? fallback : word
        }
        let summary = card["summary"]?.string.map { TextLine.block($0, max: 4000) }.flatMap { $0.isEmpty ? nil : $0 }
        self.init(title: title, summary: summary, fields: fields,
                  accept: word(card["actions"]?["accept"], Self.acceptWord), reject: word(card["actions"]?["reject"], Self.rejectWord),
                  full: card["full"]?.flag ?? false)
    }

    /// A card for a record with none (strut before #404), as strut builds
    /// its generic one: one field per top-level key of the input, strings
    /// as they are, anything else as JSON; a value over the cap cut with
    /// the marker; the first twelve keys; `full` false when anything was
    /// cut or left out, or the input is more than Peel keeps. The keys come
    /// A–Z (a decoded object keeps no order), where strut's own UI keeps the
    /// input's.
    public static func generic(title: String, summary: String?, input: JSONValue?, cut: Bool = false) -> ProposalCard {
        var fields: [Field] = []
        var full = !cut
        func field(_ label: String, _ value: JSONValue, kind given: Field.Kind? = nil) -> Field {
            var text: String
            var kind = Field.Kind.text
            if case .string(let string) = value {
                text = string
            } else {
                text = (try? value.text) ?? ""
                kind = .code
            }
            if let given { kind = given }
            if text.count > maxValue {
                text = String(text.prefix(maxValue - cutMarker.count)).trimmingCharacters(in: .whitespacesAndNewlines) + cutMarker
                full = false
            }
            return Field(label: TextLine.clean(label, max: 120), value: TextLine.block(text, max: maxValue), kind: kind)
        }
        switch input {
        case .object(let object)?:
            let keys = object.keys.sorted()
            for key in keys.prefix(maxFields) {
                guard let value = object[key], value != .null else { continue }
                fields.append(field(key, value))
            }
            if keys.count > maxFields { full = false }
        case nil, .null?:
            break
        case let value?:
            // Not an object: the whole input as one field, as code, as strut shows it.
            fields.append(field("input", value, kind: .code))
        }
        return ProposalCard(title: title, summary: summary, fields: fields, full: full)
    }

    /// Whether any field warns.
    public var hasDanger: Bool { fields.contains(where: \.danger) }
}

/// Where a proposal is: on Peel's own strut (through the bridge's card), or on
/// a box linked here (by its address).
public enum ProposalSource: Hashable, Sendable {
    case local
    /// A box's address as `Seller.base` reads it, which is how its link is
    /// kept (`BoxLink.url`): stored `box:<address>`.
    case box(URL)

    /// As stored: "" for Peel's own strut.
    public var rawValue: String {
        switch self {
        case .local: ""
        case .box(let url): JamieSource.boxPrefix + url.absoluteString
        }
    }

    public init?(rawValue: String) {
        if rawValue.isEmpty {
            self = .local
        } else if rawValue.hasPrefix(JamieSource.boxPrefix), let box = Seller.base(String(rawValue.dropFirst(JamieSource.boxPrefix.count))) {
            self = .box(box)
        } else {
            return nil
        }
    }

    public var box: URL? {
        if case .box(let box) = self { box } else { nil }
    }
}

/// One proposal and where it is.
public struct ProposalKey: Hashable, Sendable {
    public let source: ProposalSource
    public let id: String

    public init(source: ProposalSource, id: String) {
        self.source = source
        self.id = id
    }
}

/// What a post in a tribe says of strut's proposals
/// (`metadata.strut.proposals`, docs/box-proposals.md): a box's Jamie's
/// post that a turn made one carries each, with its `url` on the box's
/// strut, as a stub (id, step, title, status: `ProposalRecord.isStub`),
/// whose card is read from the box's strut; a reply saying how each ended
/// carries no url (id, step, title, status, the error). Whoever posted
/// wrote it, as with a deliverable: a card is drawn under the post, its
/// title is the post's, and nothing is done but by the click of the person
/// strut's record names. Entries Peel cannot read are skipped.
///
/// The post names its box (`box`, read with `Seller.base`) and the host
/// conversation the turn ran in, which strut's record must name for it to
/// be the card. A post that names a `workspace`, as older posts name one,
/// no box, or a box with no host conversation, reads as none.
public struct StrutProposals: Sendable, Equatable {
    /// The most read from one post.
    public static let most = 10

    /// Where the proposals are: a box (`.box`); never Peel's own strut.
    public let source: ProposalSource
    /// The host conversation the post says the turn ran in
    /// (`ProposalRecord.isHostConversation`).
    public let conversation: String?
    /// The proposals the post made, each a card under it.
    public let proposed: [ProposalRecord]
    /// How proposals ended, as the post says of each.
    public let outcomes: [ProposalRecord]

    public init(source: ProposalSource, conversation: String? = nil, proposed: [ProposalRecord], outcomes: [ProposalRecord] = []) {
        self.source = source
        self.conversation = conversation
        self.proposed = proposed
        self.outcomes = outcomes
    }

    /// `metadata.strut` of a post, or nil when it names no proposal Peel can read.
    init?(strut: JSONValue?) {
        guard case .object(let fields)? = strut, case .array(let entries)? = fields["proposals"] else { return nil }
        guard fields["workspace"] == nil,
              case .string(let address)? = fields["box"],
              // Read as a box's link is (`BoxLink.url`), so the two compare as one.
              let box = Seller.base(address),
              case .string(let thread)? = fields["conversation"],
              ProposalRecord.isHostConversation(thread) else { return nil }
        let source = ProposalSource.box(box)
        let conversation: String? = thread
        var proposed: [ProposalRecord] = []
        var outcomes: [ProposalRecord] = []
        var ids: Set<String> = []
        for entry in entries.prefix(Self.most) {
            guard case .object(var given) = entry else { continue }
            // Who proposed it, and who may accept it, are strut's record's to say (`isStrutsRecord`), never a post's.
            given["by"] = nil
            given["approver"] = nil
            // A box's Jamie sends the stub alone: anything more would be the post's words drawn as
            // the box's card, never read from it. Its card is the box's record, read as the member.
            if case .box = source { for key in ["card", "input", "summary", "rationale"] { given[key] = nil } }
            // A proposal has its address on the box's strut; an outcome names none.
            let carried = given["url"]?.string != nil
            if !carried, let error = given["error"], given["result"] == nil { given["result"] = .object(["error": error]) }
            guard let record = try? ProposalRecord(strut: given), ids.insert(record.id).inserted else { continue }
            // An outcome says how it ended, or that the step runs; one that says "pending" says nothing.
            if carried { proposed.append(record) } else if record.status != .pending { outcomes.append(record) }
        }
        guard !proposed.isEmpty || !outcomes.isEmpty else { return nil }
        self.init(source: source, conversation: conversation, proposed: proposed, outcomes: outcomes)
    }
}

/// A post in a tribe whose card a proposal is: Jamie's, in that tribe, by
/// the member who posted it (their alias as sent, which the tribes server
/// keeps unique in the tribe). The card stays on that post, and only a
/// reply in its thread from the same member says how it ended.
public struct TribePost: Sendable, Equatable {
    /// The tribe, by its key.
    public var tribe: String
    /// The post's uuid: its card is under it.
    public var uuid: String
    /// Who posted it, by alias.
    public var poster: String?
    /// The thread the post is in when it is not its own (`Message.threadRoot`):
    /// Jamie's post replies to the mention, so it is the mention's, which
    /// Jamie's outcome shares. Nil for a post that starts its thread, and
    /// for one kept before Peel recorded it.
    public var thread: String?
    /// The host conversation the post names (`StrutProposals.conversation`),
    /// which strut's record must name for it to be the card. Nil for one
    /// known only by its outcome, or kept before Peel recorded it.
    public var conversation: String?

    public init(tribe: String, uuid: String, poster: String? = nil, thread: String? = nil, conversation: String? = nil) {
        self.tribe = tribe
        self.uuid = uuid
        self.poster = poster
        self.thread = thread
        self.conversation = conversation
    }

    /// The thread its outcome comes in.
    public var threadRoot: String { thread ?? uuid }

    /// Whether strut's `record` may be this post's card: on a box, only the
    /// one made in the host conversation the post names, so a post naming
    /// any proposal the person may read (their own Jamie app's) never draws
    /// it here.
    public func carries(_ record: ProposalRecord, from source: ProposalSource) -> Bool {
        guard case .box = source else { return true }
        guard let conversation, let made = record.by.conversation else { return false }
        return made == conversation
    }
}

// MARK: - On a strut, as a person

/// How a read of one proposal on a strut ended.
public enum ProposalRead: Sendable, Equatable {
    case record(ProposalRecord)
    /// strut has no such proposal, or not for this person (404).
    case gone
    /// Not this person's to see (403).
    case forbidden
}

/// A box's strut refused a request outright, by status: a token it
/// no longer takes (401, 403), or a failure of its own. Not "no answer".
public struct StrutRefusal: Error, LocalizedError, Equatable {
    public let status: Int
    /// The box, as the person knows it.
    public let name: String

    /// Whether the person's token was the trouble.
    public var isAuth: Bool { status == 401 || status == 403 }

    public var errorDescription: String? { "\(name) refused (HTTP \(status))." }
}

/// A fresh proposal-bound Sphinx key signature for accepting an admin-only
/// proposal on a linked box (`POST /proposals/:id/decide`, strut's
/// specs/API.md §12).
public struct ProposalSignature: Sendable, Equatable {
    public let challenge: String
    public let key: String
    public let sig: String

    public init(challenge: String, key: String, sig: String) {
        self.challenge = challenge
        self.key = key
        self.sig = sig
    }

    public init(challenge: BoxChallenge, signed: VisitorSignature) {
        self.challenge = challenge.text
        self.key = signed.key
        self.sig = signed.sig
    }
}

/// How a decision on a box's strut ended.
public enum ProposalDecided: Sendable, Equatable {
    /// 200: the record after the decision (the step has run on an accept).
    case decided(ProposalRecord)
    /// 409: not to be decided now, with strut's words: decided already (in
    /// the Jamie app, or twice), or waiting on another proposal first; the
    /// record as it stands, if strut sent it.
    case alreadyDecided(ProposalRecord?, String)
    /// 403 `admin_required:`: only an admin of that strut accepts it, and
    /// this person is not one (`ProposalRecord.onlyAdminAccepts`).
    case adminOnly
    /// 403 `admin_signature_required:`: accepting an admin-only proposal
    /// with a linked-account person token requires a fresh proposal-bound
    /// Sphinx key signature.
    case adminSignatureRequired
    /// 403: not this person's to decide, or a strut from before a person could.
    case notYours(String)
    /// 400: strut refused the decision; the proposal stays pending.
    case invalid(String)
    /// 404.
    case gone
}

/// strut's proposals routes as one person (strut's specs/API.md §12), their
/// token the bearer: their own pending proposals, one by id, a decision, on
/// a linked box (`BoxClient.proposals`). A 401 is a `StrutRefusal`: `Boxes`
/// renews the box's member token once (`asMember`). Never described with
/// its token.
public struct StrutProposalClient: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The strut's base: one Peel may send a token to (`Web.isStrut`).
    public let strut: URL
    /// The strut as the person knows it: the box's short name.
    public let name: String
    private let token: String

    /// The most a proposals answer may be: the records carry their inputs.
    static let limit = 4 * 1024 * 1024

    init(strut: URL, token: String, name: String) throws {
        guard Web.isStrut(strut) else { throw PeelError("\(name)'s address could not be read.") }
        self.strut = strut
        self.token = token
        self.name = name
    }

    public var description: String { "proposals on \(name)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["strut": strut, "name": name]) }

    /// The person's own pending proposals, read with their token (strut#404:
    /// a person token sees only its own), and filtered here by `actor` too,
    /// since a strut from before it answers with everyone's: another
    /// person's is never shown. `others` counts those left out, which tells
    /// such a strut apart. `viewerAdmin` is `viewer.admin` when strut sends
    /// it, else `false` (older struts fail closed).
    public func pending(actor: String) async throws -> (mine: [ProposalRecord], others: Int, viewerAdmin: Bool) {
        var components = URLComponents(url: strut.appending(path: "proposals"), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "status", value: "pending")]
        guard let url = components?.url else { throw PeelError("\(name)'s address could not be read.") }
        let (status, data) = try await send("GET", url, what: "\(name)'s proposals", timeout: 30)
        guard status == 200 else { throw StrutRefusal(status: status, name: name) }
        guard case .object(let json)? = JSONValue(data: data), case .array(let listed)? = json["proposals"] else {
            throw PeelError("\(name)'s proposals could not be read.")
        }
        var mine: [ProposalRecord] = []
        var others = 0
        for item in listed {
            guard case .object(let fields) = item, let record = try? ProposalRecord(strut: fields) else { continue }
            if record.by.actor == actor { mine.append(record) } else { others += 1 }
        }
        return (mine, others, Self.viewerAdmin(in: json))
    }

    /// One proposal, by id, with the person's token (strut lets a person
    /// token read any proposal by id, strut#407). On 200, `viewerAdmin` is
    /// `viewer.admin` (defaulting to `false` on older struts that omit it);
    /// nil on 403/404, which carry no viewer standing.
    public func proposal(_ id: String) async throws -> (read: ProposalRead, viewerAdmin: Bool?) {
        guard ProposalRecord.isID(id) else { throw PeelError("That is not a proposal id strut gives.") }
        let (status, data) = try await send("GET", strut.appending(path: "proposals/\(id)"), what: "\(name)'s proposal", timeout: 30)
        switch status {
        case 200:
            guard case .object(let fields)? = JSONValue(data: data) else { throw PeelError("strut's proposal is not a record.") }
            return (.record(try checked(try ProposalRecord(strut: fields), is: id)), Self.viewerAdmin(in: fields))
        case 403: return (.forbidden, nil)
        case 404: return (.gone, nil)
        default: throw StrutRefusal(status: status, name: name)
        }
    }

    /// Decides proposal `id` as the person, with their token: an accept runs
    /// the step there and then. Never with an edit to the input: what the
    /// card showed is what runs. Accepting an admin-only proposal sends the
    /// fresh proposal-bound `signature` (`GET /people/challenge?proposal=<id>`).
    public func decide(
        _ id: String, accept: Bool, reason: String? = nil, signature: ProposalSignature? = nil
    ) async throws -> ProposalDecided {
        guard ProposalRecord.isID(id) else { throw PeelError("That is not a proposal id strut gives.") }
        var body: [String: JSONValue] = ["action": .string(accept ? "accept" : "reject")]
        if let reason, !reason.isEmpty { body["reason"] = .string(reason) }
        if let signature {
            body["signature"] = .object([
                "challenge": .string(signature.challenge),
                "key": .string(signature.key),
                "sig": .string(signature.sig),
            ])
        }
        let (status, data) = try await send("POST", strut.appending(path: "proposals/\(id)/decide"),
                                            json: Data(try JSONValue.object(body).text.utf8), what: "\(name)'s proposal", timeout: 120)
        let json = JSONValue(data: data) ?? .null
        let said = json["error"]?.string
        let words = { TextLine.clean(said ?? "HTTP \(status)", max: 300) }
        switch status {
        case 200: return .decided(try checked(try ProposalRecord(strut: data), is: id))
        case 409:
            var read: ProposalRecord?
            if case .object(let record)? = json["proposal"] { read = try? checked(try ProposalRecord(strut: record), is: id) }
            return .alreadyDecided(read, words())
        case 403:
            if said?.hasPrefix("admin_required:") == true { return .adminOnly }
            if said?.hasPrefix("admin_signature_required:") == true { return .adminSignatureRequired }
            return .notYours(words())
        case 400: return .invalid(words())
        case 404: return .gone
        default: throw StrutRefusal(status: status, name: name)
        }
    }

    /// Whether strut said the caller is an admin (`viewer.admin == true`);
    /// false when absent (older strut) or anything other than JSON `true`.
    private static func viewerAdmin(in fields: [String: JSONValue]) -> Bool {
        if case .bool(let admin)? = fields["viewer"]?["admin"] { return admin }
        return false
    }

    /// `record` when it is the one asked for; a strut answering for another is not read.
    private func checked(_ record: ProposalRecord, is id: String) throws -> ProposalRecord {
        guard record.id == id else { throw PeelError("\(name) answered for another proposal.") }
        return record
    }

    /// One request with the person's token.
    private func send(_ method: String, _ url: URL, json: Data? = nil, what: String, timeout: TimeInterval) async throws -> (Int, Data) {
        try await Web.requestStrut(method, url, json: json, bearer: token, limit: Self.limit, what: what, timeout: timeout)
    }
}

extension BoxClient {
    /// strut's proposals on this box as `link`'s member, with their token: a
    /// 401 is a `StrutRefusal`, which `Boxes.asMember` renews once.
    public func proposals(_ link: BoxLink) throws -> StrutProposalClient {
        try StrutProposalClient(strut: box, token: link.token, name: title)
    }
}

extension JSONValue {
    /// `key` of an object; nil for anything else.
    public subscript(key: String) -> JSONValue? {
        if case .object(let object) = self { object[key] } else { nil }
    }

    /// A reply's bytes as JSON; nil for anything else.
    init?(data: Data) {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        self = value
    }
}
