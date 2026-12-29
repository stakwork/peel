import AgentKit
import Foundation
import PeelCore

/// Who sent something, as `ChatRow.People.sender(of:inTribe:)` names them:
/// you, the contact, or a tribe member by the alias they sent.
public struct Sender: Equatable, Sendable {
    /// What someone who sent no name is called, everywhere.
    public static var unnamed: String { String(localized: "Someone", table: "Shared") }

    /// The name they go by; nil when they sent none.
    public var alias: String?
    public var photoURL: String?
    /// Their colour, on their initials and name.
    public var hue: PersonHue
    public var isMe = false

    /// Their name as a run header shows it: yours is your alias.
    public var name: String { alias ?? (isMe ? String(localized: "You", table: "Shared") : Self.unnamed) }
    /// As quotes and lists name them: you are "You".
    public var label: String { isMe ? String(localized: "You", table: "Shared") : name }
    /// What their avatar's initials come from: "?" with no name.
    public var avatarName: String { alias ?? "?" }
}

extension Sender {
    /// A tribe member as their message names them (decoded from it), for
    /// whatever names someone else in a tribe: the rows, notes, mentions,
    /// notifications. Never you: `People` names you.
    public init(member message: Message, colours: [String: String] = [:]) {
        let details = message.senderDetails
        self.init(alias: details.alias, photoURL: details.photoURL,
                  hue: PersonHue(pubkey: message.chat, alias: details.alias, inTribe: true, synced: colours))
    }
}

/// What a reply quotes: the parent and its sender, or a note that it is not here.
public enum Quote: Equatable, Sendable {
    case message(Message, Sender)
    /// The parent is older than this Mac's history, or the link is broken.
    case missing
}

/// One row of a conversation, worked out once per change in a single pass:
/// a message (or a run of one sender's images, or a collapsed thread), a
/// request to join, or a note; in a thread also its original and the
/// "N replies" line. Names and photos are decoded here, once per message.
public struct ChatRow: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case message, request, note
        /// A control message's quiet line (`Message.controlLine(by:)`), never a bubble.
        case control(String)
        /// Sats sent in a direct message (type 5).
        case payment
        /// A payment request with its invoice (type 2).
        case paymentRequest
        /// A thread's original that is not stored here.
        case missingOriginal
        /// "N replies" under a thread's original.
        case replies(Int)
    }

    public let id: String
    public var kind: Kind
    /// What actions act on: the newest of an image run (Boost included; a
    /// tile's own menu offers none), the original of a collapsed thread.
    public var message: Message
    /// In a tribe: the member's name and photo show beside their messages.
    public var inTribe: Bool
    /// A run of one sender's images (two or more), oldest first.
    public var images: [Message] = []
    public var summary: ThreadSummary?
    /// The boosts on `message` (the original, for a collapsed thread).
    public var boosts: BoostSummary?
    /// Whether to offer Boost: someone else's boostable message we have not
    /// boosted yet (Tom, 2026-10-07; the official apps offer it again). Our
    /// failed boost on it offers Retry and Discard under it instead; the
    /// engine's `quickBoost` holds the same rule.
    public var canBoost: Bool { message.isBoostable && boosts?.hasOwnBoost != true }
    public var quote: Quote?
    /// For a request to join: whether the owner approved, once answered.
    public var approved: Bool?
    /// For a control message: the agent's request whose card waits on you
    /// (`AppModel.waitingCards`), what the card shows, drawn in its place.
    public var approval: ToolIntent?
    /// In the agent's DM (`rows(agentDM:)`): an agent's message, drawn with
    /// Peel's logo and AGENT.
    public var byAgent = false
    /// In the agent's DM (`rows(agentDM:)`): the tools an agent's reply ran.
    public var agentTools: [AgentToolLine] = []
    /// In the agent's DM: the job an agent's message is about, and what it
    /// points to. In a tribe, `agentArtifacts` is what a member's message
    /// points to from strut's entries (Jamie's deliverables,
    /// `Message.strutArtifacts`): anyone could have sent them, so they open
    /// only on a box the reader is linked to, an app after a confirm.
    public var agentJob: AgentJob?
    public var agentArtifacts: [AgentArtifact] = []
    /// In a tribe: strut's proposals a member's (Jamie's) post made, each
    /// a card under it (`Message.strutProposals`, docs/jamie-tribes.md,
    /// "Proposals in a tribe"), as they stand in `AppModel.proposals`; the
    /// person each one's record names decides it from there, on its box.
    public var strutProposals: StrutProposals?
    /// In the agent's DM: a request to this Mac as one row, how it ended
    /// folded in (no ack or result lines of its own).
    public var agentRequest: AgentRequest?
    /// In the agent's DM: reads asked back to back and done, as one row
    /// (`AgentReads`), oldest first, this row's own first; empty for a
    /// row that stands alone.
    public var agentReads: [AgentRead] = []
    /// Its folded reads as one line and steps; nil for a row that stands alone.
    public var reads: AgentReads? { agentReads.isEmpty ? nil : AgentReads(agentReads) }
    /// For a payment request: its invoice and whether it is paid.
    public var paymentRequest: PaymentRequest?
    /// For a paid attachment: locked, being bought, unlocked, or ours for sale.
    public var purchase: PurchaseState?
    /// A call message (or text that is only a call link) that passed the
    /// checks against the account's call server: drawn as the call card.
    public var call: CallLink?
    /// The first tribe or contact link in the text: drawn as a card under
    /// the text, which shows without it (`MessageLink.card`).
    public var card: MessageLink.Card?
    /// A GIF from Giphy: drawn above its caption, the row's text.
    public var giphy: Giphy?
    /// A shared location (`metadata.peel.location`): drawn as an inline map card.
    public var location: LocationPayload?
    /// Folded live-location session state when `location?.kind == .live`.
    public var liveLocation: LiveLocationState?
    /// Whether the links in its words show their pages' titles and icons
    /// unasked (`LinkPreviewCache`). Reading a page tells its site this
    /// device's address, and that the message was read. So only yours, and
    /// those of a contact you have written to, in a direct message
    /// (`AppModel.loadsContactLinks`): never a tribe member's, who may be a
    /// stranger, unless you turned the tribe's link previews on
    /// (`AppModel.showsLinkPreviews(in:)`), nor words an agent chose,
    /// whoever they are from (`Message.keepsLinksUnread`). In a message with
    /// more than `mostPreviews` links, none do.
    public var loadsLinkPreviews = false
    /// A message too long to lay out in a list (`MessageMarkup.isLong`): the
    /// row draws this bounded preview and "Show more", which opens the whole
    /// text in the reader (`AppModel.openReader`), outside any list.
    public var longPreview: MessageMarkup.Preview?
    public var sender: Sender
    /// In a tribe, someone else's alias as sent; nil in a direct message.
    public var member: String? { inTribe && !sender.isMe ? sender.alias : nil }
    /// The sender's zone when they wrote it, if they shared one: the
    /// message's own offset, else the run's (`AppModel.withSenderZones`).
    /// Never for yours.
    public var senderZone: TimeZone?
    /// The messages the row stands for, oldest first: a run's images, a
    /// collapsed thread's newest, else its own.
    public var shown: [Message] {
        if let latest { return [latest] }
        if !agentReads.isEmpty { return agentReads.map(\.message) }
        return images.isEmpty ? [message] : images
    }

    /// The message text as shown in the chat: for an agent's reply, a raw
    /// bridge error such as a rejected API key is replaced with a friendly
    /// sentence (hiding raw JSON and any key fragments).
    public var displayText: String {
        let raw = message.shownText
        if byAgent, let friendly = AgentErrorClassifier.friendlyBridgeReply(raw) {
            return friendly
        }
        return raw
    }

    /// Where the row sits in time: a collapsed thread at its newest message.
    public var date: Date
    public var startsDay = false
    /// "New messages" goes above this row: the first incoming one past the
    /// read marker the chat had when it was opened.
    public var startsNew = false
    /// For a collapsed thread: its newest message, which placed the row.
    public var latest: Message?
    public var startsRun = false
    public var endsRun = true

    /// Images sent within this long of each other, by one sender, share a grid.
    public static let imageRunGap: TimeInterval = 60

    /// Each link's page is a request from this device, and its answer draws
    /// the links on screen again.
    private static let mostPreviews = 10

    /// Who the rows name: you, and in a direct message the contact (a
    /// tribe's members name themselves on their messages).
    public struct People: Sendable {
        public var me: Sender
        public var contact: Sender
        /// The colours other devices gave (`AppModel.syncedColours`), for a
        /// tribe member's hue.
        public var colours: [String: String] = [:]

        /// The one way a message's sender is named: you, in a tribe the
        /// member (decoded from the message), else the contact.
        public func sender(of message: Message, inTribe: Bool) -> Sender {
            if message.fromMe { return me }
            return inTribe ? Sender(member: message, colours: colours) : contact
        }
    }

    /// The rows of a chat (`threads` collapsed), or of a thread: with
    /// `threadRoot` set, its `original` (or a note that it is missing) and
    /// "N replies" come first. `newAfter` is the read marker that places "New messages".
    /// `contactLinks`: a contact's links may load once you have written to
    /// them (`loadsLinkPreviews`); `tribeLinks`: every member's may, in a
    /// tribe whose link previews you turned on.
    public static func rows(
        _ messages: [Message], threads: [String: ThreadSummary] = [:], parents: [String: Message],
        boosts: [String: BoostSummary] = [:], requests: [Int64: PaymentRequest] = [:],
        purchases: [Int64: PurchaseState] = [:], liveLocations: [String: LiveLocationState] = [:],
        inTribe: Bool, people: People, callServer: String? = nil,
        threadRoot: String? = nil, original: Message? = nil, newAfter: Int64? = nil,
        approvals: [String: ToolIntent] = [:], agentDM: Bool = false, contactLinks: Bool = false, tribeLinks: Bool = false
    ) -> [ChatRow] {
        let foldedLocations: [String: LiveLocationState] = liveLocations.isEmpty
            ? LiveLocationState.fold(from: messages, inTribe: inTribe)
            : liveLocations
        var answers: [String: Bool] = [:]
        for message in messages where message.type == MessageType.memberApprove || message.type == MessageType.memberReject {
            if let request = message.replyUUID { answers[request] = message.type == MessageType.memberApprove }
        }
        let boostsOn = { (message: Message) in message.uuid.flatMap { boosts[$0] } }
        var rows: [ChatRow] = []
        rows.reserveCapacity(messages.count + 2)
        // A thread's rows start with its original (or, when only its replies
        // are stored, a note in its place) and the reply count.
        if let threadRoot, let anchor = original ?? messages.first {
            let kind: Kind = original == nil ? .missingOriginal
                : anchor.isControlLine(inTribe: inTribe) ? .control(anchor.controlLine(by: people.sender(of: anchor, inTribe: inTribe)))
                : .message
            rows.append(row(anchor, kind: kind, id: "o\(threadRoot)", inTribe: inTribe, people: people))
            rows.append(row(anchor, kind: .replies(messages.count), id: "r\(threadRoot)", inTribe: inTribe, people: people))
        }
        var newAfter = newAfter
        var cardRows: [String: Int] = [:]
        // In a direct message, a device request is one row, on its newest
        // copy (where its card is while up), with how this Mac answered it
        // from its result that went; a status line ("Waiting for your Mac")
        // is its line; an ack, a result or a cancel has no row of its own.
        var requestRows: [String: Int64] = [:]
        var answered: [String: ControlEnvelope] = [:]
        if !inTribe {
            for message in messages {
                guard case .envelope(let envelope)? = message.control else { continue }
                if envelope.op == .request, let id = envelope.id, let row = message.id { requestRows[id] = row }
                if envelope.op == .result, message.fromMe, message.delivery != .failed, let re = envelope.re,
                   envelope.status != nil { answered[re] = envelope }
            }
        }
        for message in messages {
            // Hidden live-location updates (`live_update`, `live_stop`) fold into their `live` row.
            if message.isHiddenLocationUpdate { continue }
            // A control message is only its line, never a thread's row.
            let controlLine = message.isControlLine(inTribe: inTribe)
                ? message.controlLine(by: people.sender(of: message, inTribe: inTribe)) : nil
            if controlLine?.isEmpty == true { continue }
            var request: AgentRequest?
            if !inTribe, controlLine != nil, case .envelope(let envelope)? = message.control, envelope.op != .status,
               envelope.op == .request || message.fromMe || agentDM {
                // Your Mac's ack, result or cancel, and a request's older copies,
                // have no row; anyone else's own line stays (in the agent chat, the
                // agent's cancels are the bridge's too).
                guard envelope.op == .request, let id = envelope.id, requestRows[id] == message.id else { continue }
                request = AgentRequest(envelope, answer: answered[id])
                // Outside the agent chat any contact could send one: named, as its line was.
                if !agentDM { request?.asker = people.sender(of: message, inTribe: inTribe).label }
            }
            // A collapsed thread's row stands for its newest message, which this is.
            let collapsed = message.standsForThread && controlLine == nil ? message.threadUUID.flatMap { threads[$0] } : nil
            // No row that would draw nothing (blank space under the last
            // row, Tom 2026-10-08), or only "Original message not
            // available": "New messages" goes to the next.
            if message.isBlank, collapsed == nil, boostsOn(message) == nil,
               (quote(message, parents: parents, threadRoot: threadRoot, inTribe: inTribe, people: people) ?? .missing)
                == .missing { continue }
            // What counts as unread (`Storage.readStates`): text, attachments, payments.
            let startsNew = newAfter.map { message.countsAsUnread(after: $0) } ?? false
            if startsNew { newAfter = nil }
            if let summary = collapsed {
                var row = row(summary.original, kind: .message, id: "t\(summary.uuid)", inTribe: inTribe, people: people)
                row.startsNew = startsNew
                row.latest = message
                row.summary = summary
                row.date = message.date
                rows.append(row)
                continue
            }
            let kind: Kind = controlLine.map(Kind.control) ?? (message.isSaid ? .message
                : message.type == MessageType.directPayment ? .payment
                : message.type == MessageType.invoice ? .paymentRequest
                : message.type == MessageType.memberRequest && !message.fromMe ? .request : .note)
            var row = row(message, kind: kind, id: "m\(message.id ?? 0)", inTribe: inTribe, people: people)
            if kind == .message, !startsNew, let last = rows.last,
               last.takes(message, sender: row.sender, boosted: { boostsOn($0) != nil }) {
                rows[rows.count - 1].images = (last.images.isEmpty ? [last.message] : last.images) + [message]
                rows[rows.count - 1].message = message
                continue
            }
            if kind == .message, agentDM, !message.fromMe {
                // An agent's reply answers the message just above: no quote, its tool
                // rows instead, but for its requests to this Mac, which have their own.
                row.byAgent = true
                row.agentTools = message.agentTools.filter { !$0.name.hasPrefix("sphinx") }
                row.agentJob = message.agentJob
                row.agentArtifacts = message.agentArtifacts
            } else if kind == .message {
                row.quote = quote(message, parents: parents, threadRoot: threadRoot, inTribe: inTribe, people: people)
            }
            if kind == .request { row.approved = message.uuid.flatMap { answers[$0] } }
            // One card per request, on its newest copy (the bridge may ask again).
            if case .control = kind, !approvals.isEmpty, case .envelope(let request)? = message.control,
               request.op == .request, let id = request.id, let approval = approvals[id] {
                if let earlier = cardRows[id] { rows[earlier].approval = nil }
                row.approval = approval
                cardRows[id] = rows.count
            }
            row.startsNew = startsNew
            row.agentRequest = request
            if kind == .paymentRequest { row.paymentRequest = message.id.flatMap { requests[$0] } }
            rows.append(row)
        }
        // Ids are unique by construction; should one ever repeat, the newest
        // row keeps it. A repeated id leaves the lazy list room for a row it
        // never draws: blank space under the newest message.
        var seen = Set<String>()
        rows = rows.reversed().filter { seen.insert($0.id).inserted }.reversed()
        if agentDM { rows = foldingReads(rows) }
        // Every message row, a collapsed thread's and a thread's original included.
        for index in rows.indices where rows[index].kind == .message {
            rows[index].call = callServer.flatMap { CallLink(in: rows[index].message, server: $0) }
            if rows[index].call == nil, !rows[index].message.deleted {
                let text = rows[index].displayText
                // A long message gets no card: finding one reads every word of
                // hundreds of kilobytes on each rebuild, and its links are all in
                // the reader. It gets its bounded preview instead (`longPreview`).
                if let preview = MessageMarkup.preview(of: text) {
                    rows[index].longPreview = preview
                } else {
                    rows[index].card = MessageLink.card(in: text)
                }
                rows[index].giphy = rows[index].message.giphy
                rows[index].location = rows[index].message.location
                if let loc = rows[index].location, loc.kind == .live {
                    rows[index].liveLocation = foldedLocations[loc.id]
                        ?? LiveLocationState(start: loc, message: rows[index].message, inTribe: inTribe)
                }
            }
            rows[index].boosts = boostsOn(rows[index].message)
            rows[index].purchase = rows[index].message.id.flatMap { purchases[$0] }
        }
        // Someone you have not answered may be a stranger: anyone with your
        // code can add you, and the core asks nobody. What an agent sent as
        // you is no answer of yours.
        let contactLinks = tribeLinks || contactLinks
            && (messages + [original].compactMap(\.self)).contains { $0.fromMe && $0.isSaid && !$0.keepsLinksUnread }
        for index in rows.indices {
            let message = rows[index].message
            rows[index].loadsLinkPreviews = (message.fromMe || contactLinks) && !message.keepsLinksUnread
                && !MessageMarkup.mayLink(rows[index].longPreview?.text ?? rows[index].displayText, moreThan: mostPreviews)
        }
        // A boost from someone else, on any message, is new: above the first of those.
        if let after = newAfter, let index = rows.firstIndex(where: { row in
            (row.boosts?.boosts.contains { !$0.fromMe && ($0.serverIndex ?? -1) > after } ?? false)
        }) {
            rows[index].startsNew = true
        }
        // Runs: one sender, a few minutes apart, on one day. The last of a run
        // shows the time under it; in a tribe the first shows the name.
        for index in rows.indices {
            guard index > 0 else {
                rows[index].startsDay = true
                rows[index].startsRun = true
                continue
            }
            let previous = rows[index - 1], row = rows[index]
            let startsDay = !Calendar.current.isDate(row.date, inSameDayAs: previous.date)
            let startsRun = startsDay || row.startsNew || row.kind != .message || previous.kind != .message
                || row.summary != nil || previous.summary != nil || previous.message.fromMe != row.message.fromMe
                || row.date.timeIntervalSince(previous.date) > 5 * 60 || row.sender.name != previous.sender.name
            rows[index - 1].endsRun = startsRun
            rows[index].startsDay = startsDay
            rows[index].startsRun = startsRun
        }
        return rows
    }

    /// Reads asked back to back, no more than `AgentReads.gap` apart on one
    /// day, as their first row (`agentReads`): an agent's look around the
    /// chats is one line, not one per chat. One still on this Mac folds too,
    /// so a run's reads land in its line rather than as rows that then go;
    /// a read that failed or was refused stays a row of its own between them.
    private static func foldingReads(_ rows: [ChatRow]) -> [ChatRow] {
        var folded: [ChatRow] = []
        folded.reserveCapacity(rows.count)
        let calendar = Calendar.current
        for row in rows {
            let head = folded.count - 1
            if let read = row.quietRead, !row.startsNew, head >= 0, let first = folded[head].quietRead {
                let previous = (folded[head].agentReads.last?.message ?? folded[head].message).date
                if row.date.timeIntervalSince(previous) <= AgentReads.gap, calendar.isDate(row.date, inSameDayAs: previous) {
                    if folded[head].agentReads.isEmpty {
                        folded[head].agentReads = [AgentRead(message: folded[head].message, request: first)]
                    }
                    folded[head].agentReads.append(AgentRead(message: row.message, request: read))
                    continue
                }
            }
            folded.append(row)
        }
        return folded
    }

    /// This row's request when it is a read done or not yet answered: one that may fold.
    private var quietRead: AgentRequest? {
        guard approval == nil, let request = agentRequest, request.asker == nil, request.status == .done || request.status == nil,
              AgentReads.Kind(request.kind) != nil else { return nil }
        return request
    }

    /// A row for one message, its sender worked out once. In a tribe, a
    /// member's message row carries strut's entries, the tribe's one rule
    /// beside "no control lines": their deliverables (Jamie's replies,
    /// docs/jamie-tribes.md), opened only on your own linked boxes, and the
    /// proposals their post made, each a card under it; on the post's own
    /// row, on the row that stands for it once replies fold it into its
    /// thread, and at the top of its thread. Never yours.
    private static func row(_ message: Message, kind: Kind, id: String, inTribe: Bool, people: People) -> ChatRow {
        var row = ChatRow(id: id, kind: kind, message: message, inTribe: inTribe,
                          sender: people.sender(of: message, inTribe: inTribe), date: message.date)
        if inTribe, kind == .message, !message.fromMe, let entries = message.strutEntries {
            row.agentArtifacts = entries.artifacts
            if let proposals = entries.proposals, !proposals.proposed.isEmpty { row.strutProposals = proposals }
        }
        return row
    }

    /// Only text and attachments are quoted, and not one with no words (it
    /// has no row to go to); a reply to the thread's own original is not,
    /// inside that thread. The parent's sender is named here, not while drawing.
    private static func quote(
        _ message: Message, parents: [String: Message], threadRoot: String?, inTribe: Bool, people: People
    ) -> Quote? {
        guard let reply = message.replyUUID, reply != threadRoot else { return nil }
        guard let parent = parents[reply] else { return .missing }
        // A control message is a line, never quoted as talk.
        guard parent.isContent, !parent.isBlank, !parent.isControlLine(inTribe: inTribe), !parent.isHiddenLocationUpdate else { return nil }
        return .message(parent, people.sender(of: parent, inTribe: inTribe))
    }

    /// The uuids a jump finds this row by: its own, its run of images', and
    /// the original of its thread. None for a row that is not a message's.
    public var heldUUIDs: [String] {
        switch kind {
        case .message, .payment, .paymentRequest, .control: break
        default: return []
        }
        return ([message.uuid] + images.map(\.uuid) + agentReads.dropFirst().map(\.message.uuid)
                + [summary?.original.uuid]).compactMap { $0 }
    }

    /// Whether this is the row a jump to the message with `uuid` goes to.
    public func holds(_ uuid: String?) -> Bool {
        guard let uuid else { return false }
        return heldUUIDs.contains(uuid)
    }

    /// Whether `next` joins this row's run of images. A run's row carries
    /// only its newest image's boosts, and its tiles offer no Boost, so a
    /// boosted image keeps a row of its own, its chip under it alone.
    private func takes(_ next: Message, sender: Sender, boosted: (Message) -> Bool) -> Bool {
        guard kind == .message, summary == nil, message.attachmentKind == .image, next.attachmentKind == .image,
              (message.content ?? "").isEmpty, message.fromMe == next.fromMe, sender.name == self.sender.name,
              message.replyUUID == next.replyUUID, message.threadUUID == next.threadUUID,
              Self.settled(message), Self.settled(next),
              // A paid image is bought on its own, never in a grid.
              message.attachmentPriceMsat == nil, next.attachmentPriceMsat == nil,
              !boosted(message), !boosted(next),
              next.date.timeIntervalSince(message.date) <= Self.imageRunGap else { return false }
        return true
    }

    /// Not still uploading, sending or failed: those keep their own row and actions.
    private static func settled(_ message: Message) -> Bool {
        guard message.fromMe else { return true }
        return message.uploadState != .pending && message.uploadState != .failed
            && (message.delivery == .delivered || message.delivery == nil)
    }
}

/// A request from the agent to this Mac, as its DM's row says it: what was
/// asked, and how this Mac answered (nil while it works on it), with what
/// it answered: a read's chat data, a send's "Sent to …", why not.
public struct AgentRequest: Equatable, Sendable {
    public let kind: String
    /// What it was asked, as the agent wrote it.
    public var args: PeelCore.JSONValue?
    public let status: ControlEnvelope.Status?
    /// Whether it waits on your answer on the Mac's card: a send in
    /// conversation, an approval, a change to your calendar. An
    /// automation's send goes on its grant.
    public let asks: Bool
    /// The answer's text (`result.text`), as this Mac sent it.
    public var text: String?
    /// Why it was not done, as this Mac said it.
    public var reason: String?
    /// Who asked, outside the agent chat: any contact can send a request.
    public var asker: String?
    /// After this second it is never done (`not_after`): unanswered by then, too late.
    public var notAfter: Int64?

    public init(kind: String, args: PeelCore.JSONValue? = nil, status: ControlEnvelope.Status?, asks: Bool = false,
                text: String? = nil, reason: String? = nil, notAfter: Int64? = nil) {
        self.kind = kind
        self.notAfter = notAfter
        self.args = args
        self.status = status
        self.asks = asks
        self.text = text
        self.reason = reason
    }

    /// `request`, answered by `answer` (this Mac's result), if it was.
    init(_ request: ControlEnvelope, answer: ControlEnvelope?) {
        let kind = request.kind ?? ""
        var automation = false
        if case .object(let args)? = request.args { automation = args["automation"].map { $0 != .null } ?? false }
        var text: String?
        if case .object(let result)? = answer?.result, case .string(let said)? = result["text"] { text = said }
        self.init(kind: kind, args: request.args, status: answer?.status,
                  asks: kind == "approve" || kind == "send" && !automation || kind.hasPrefix("calendar.") && kind != "calendar.events",
                  text: text, reason: answer?.error,
                  notAfter: request.notAfter)
    }

    /// Unanswered past its expiry, as the Mac judges it
    /// (`ControlEnvelope.isPast`): nothing will be done, whatever comes.
    public func isExpired(at now: Date) -> Bool {
        status == nil && notAfter.map { ControlEnvelope.isPast($0, at: now) } == true
    }

    /// When the row says something else without a new message: the second
    /// its expiry is past, while unanswered in the agent chat
    /// (`TimelineSchedule.redrawing(at:)`).
    public var changesAt: Date? {
        status == nil && asker == nil ? notAfter.map { Date(timeIntervalSince1970: TimeInterval($0 + 1)) } : nil
    }

    /// What the row says: "Read your unread messages", after who asked
    /// outside the agent chat ("Kate: Read your unread messages").
    public var label: String { asker.map { String(localized: "\($0): \(words)", table: "Shared") } ?? words }

    /// "Read your unread messages", by the request's kind.
    public var words: String {
        switch kind {
        case "chats.list": String(localized: "Read your chats", table: "Shared")
        case "chats.read": String(localized: "Read a chat", table: "Shared")
        case "chats.threads": String(localized: "Read threads", table: "Shared")
        case "chats.unseen": String(localized: "Read your unread messages", table: "Shared")
        case "chats.search": String(localized: "Search your messages", table: "Shared")
        case "attachments.read": String(localized: "Read an attachment", table: "Shared")
        case "send": String(localized: "Send a message", table: "Shared")
        case "approve": String(localized: "Asked for your approval", table: "Shared")
        case "calendar.events": String(localized: "Read your calendar", table: "Shared")
        case let kind where kind.hasPrefix("calendar."): String(localized: "Change your calendar", table: "Shared")
        default: String(localized: "Asked your Mac", table: "Shared")
        }
    }

    /// How it ended at `now`, after the words: nil when it was done, as
    /// asked; unanswered past its expiry, too late, as the Mac would answer.
    /// Outside the agent chat, one never answered was not this Mac's.
    public func outcome(at now: Date) -> String? {
        switch isExpired(at: now) && asker == nil ? .expired : status {
        case nil where asker != nil: String(localized: "Not answered", table: "Shared")
        case nil: String(localized: "on your Mac…", table: "Shared")
        case .done?: nil
        case .denied?: String(localized: "Declined", table: "Shared")
        case .expired?: String(localized: "Too late, nothing done", table: "Shared")
        case .failed?: String(localized: "Could not do it", table: "Shared")
        case .unknown?: String(localized: "Not sure it went", table: "Shared")
        }
    }

    /// How it ended at `now` on a device that never answers it (the phone,
    /// decision 9): its card waits on the Mac rather than working there.
    public func outcomeElsewhere(at now: Date) -> String? {
        status == nil && asks && !isExpired(at: now) ? String(localized: "Waiting for your approval on your Mac", table: "Shared") : outcome(at: now)
    }
}

