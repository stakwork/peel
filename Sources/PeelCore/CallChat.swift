import Foundation

/// One line of a call's chat: what a person typed, what Jamie answered, or
/// what Jamie heard a person say. In memory for the one call only.
public struct CallChatMessage: Sendable, Equatable, Identifiable {
    public let id: String
    public let timestamp: Date
    /// Markdown, as the sender wrote it (Jamie's replies are markdown).
    public let text: String
    /// The name the sender joined the call with; nil for Jamie's own messages.
    public let sender: String?
    /// A person's spoken command, echoed by Jamie as their row.
    public let isVoice: Bool
    /// What a reply of Jamie's points to, from strut's own entries beside it
    /// (`strut`); the same deliverables are links in `text` too (`shownText`).
    public let artifacts: [AgentArtifact]

    public init(id: String, timestamp: Date, text: String, sender: String?, isVoice: Bool = false,
                artifacts: [AgentArtifact] = []) {
        self.id = id
        self.timestamp = timestamp
        self.text = text
        self.sender = sender
        self.isVoice = isVoice
        self.artifacts = artifacts
    }

    /// Jamie's messages carry no sender.
    public var isFromJamie: Bool { sender?.isEmpty ?? true }

    /// The text to show: with `artifacts` under it, without the list of
    /// links (`- [Title](url)` lines) that names the same deliverables.
    public var shownText: String {
        guard !artifacts.isEmpty else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.range(of: #"^\s*[-*]\s+\[[^\]]*\]\([^)\s]+\)\s*$"#, options: .regularExpression) == nil }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The call chat's wire format, the same one Sphinx Mac and Hive's voice
/// page speak on LiveKit's data channel: UTF-8 JSON on `topic`, reliable.
public enum CallChatWire {
    /// The data topic every chat message and Jamie's status rows travel on.
    public static let topic = "lk-chat-topic"

    /// What a payload on `topic` turned out to be.
    public enum Incoming: Sendable, Equatable {
        case message(CallChatMessage)
        /// Jamie is working on a request (`status: processing`). Not a chat
        /// message: never kept in the history.
        case status(id: String)
    }

    /// Every field the wire carries; unknown ones are ignored, and a field
    /// of the wrong shape (a control payload's, say) fails the decode.
    private struct Payload: Decodable {
        var id: String?
        var timestamp: Double?
        var message: String?
        var sender: String?
        var status: String?
        var voice: Bool?
        /// strut's entries for a reply and the workspace whose strut ran it:
        /// `{workspace, artifacts}` (sphinx-voice plans/call-artifacts.md).
        /// Any JSON, so a bad one never costs the message.
        var strut: JSONValue?
    }

    /// What Peel sends. The timestamp is a whole number of milliseconds.
    private struct Outgoing: Encodable {
        let id: String
        let timestamp: Int64
        let message: String
        let sender: String
    }

    /// A message as Peel sends it: `{id, timestamp (epoch ms), message, sender}`.
    public static func encode(id: String, timestamp: Date, text: String, sender: String) -> Data {
        let outgoing = Outgoing(
            id: id, timestamp: Int64((timestamp.timeIntervalSince1970 * 1000).rounded()), message: text, sender: sender
        )
        return (try? JSONEncoder().encode(outgoing)) ?? Data()
    }

    /// Nil for anything that is not a chat message or a status row: other
    /// payloads on the topic (`{"type":"tts-toggle"}`), malformed JSON and
    /// empty or whitespace-only text. A message's `strut` is read only
    /// `fromJamie`: what it names opens with this person's own access.
    public static func decode(_ data: Data, fromJamie: Bool = false) -> Incoming? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              let id = payload.id, !id.isEmpty
        else { return nil }
        let time = Date(timeIntervalSince1970: (payload.timestamp ?? Date.now.timeIntervalSince1970 * 1000) / 1000)
        if let status = payload.status {
            return status == "processing" ? .status(id: id) : nil
        }
        guard let text = payload.message, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let sender = payload.sender?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .message(CallChatMessage(
            id: id, timestamp: time, text: text, sender: sender?.isEmpty == false ? sender : nil,
            isVoice: payload.voice == true, artifacts: fromJamie ? artifacts(payload.strut) : []
        ))
    }

    /// strut's entries in `strut`, each resolved against its workspace (a
    /// Hive org's); with `box`, where there is none, on the box whose own
    /// strut ran it (a tribe's post, docs/box-proposals.md, "From a box"; never
    /// a call's chat). None with neither.
    static func artifacts(_ strut: JSONValue?, box readsBox: Bool = false) -> [AgentArtifact] {
        guard case .object(let fields)? = strut, case .array(let entries)? = fields["artifacts"] else { return [] }
        let read = entries.prefix(AgentArtifact.most)
        switch (fields["workspace"], fields["box"]) {
        case (.string(let workspace)?, _):
            return read.compactMap { AgentArtifact(strutEntry: $0, workspace: workspace) }
        case (nil, .string(let address)?) where readsBox:
            // Read as a box's link is (`BoxLink.url`), so the two compare as one.
            guard let box = Seller.base(address) else { return [] }
            return read.compactMap { AgentArtifact(strutEntry: $0, box: box) }
        default:
            return []
        }
    }

    /// `text` with its last word, an `@` or the start of `@jamie` in any
    /// case (`@`, `@j`, `@JAM`, `@jamie`), completed to `@Jamie ` for the Tab
    /// key. Nil when the text does not end in such a word (a space after it,
    /// an address, or another name), so Tab then does what it always does.
    public static func completingJamie(_ text: String) -> String? {
        guard text.last?.isWhitespace == false else { return nil }
        let start = text.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        let word = text[start...]
        guard word.hasPrefix("@") else { return nil }
        let typed = word.dropFirst().lowercased()
        guard typed.count <= "jamie".count, "jamie".hasPrefix(typed) else { return nil }
        return String(text[..<start]) + "@Jamie "
    }

    /// Whether `text` asks Jamie: an `@jamie` (any case) at the start or
    /// after whitespace, and not the start of a longer word or an address.
    public static func mentionsJamie(_ text: String) -> Bool {
        text.range(of: #"(?i)(^|\s)@jamie\b"#, options: .regularExpression) != nil
    }

    /// Whether a participant is Jamie, the call's voice agent: named Jamie,
    /// with the `tts` attribute sphinx-voice sets once it joins. Without the
    /// attribute it is a person who happens to be called Jamie.
    public static func isJamie(name: String?, attributes: [String: String]) -> Bool {
        name?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("Jamie") == .orderedSame
            && attributes["tts"] != nil
    }

    /// Whether Jamie says its replies aloud, as its `tts` attribute has it.
    /// sphinx-voice starts every call with it `off`.
    public static func jamieSpeaks(_ attributes: [String: String]) -> Bool {
        attributes["tts"] == "on"
    }

    /// Whether a box's Jamie is recording the call on the canvas, as its
    /// `recording` attribute has it (stadeum plans/call-canvas.md §4): "true"
    /// while it records, empty once it stops.
    public static func jamieRecords(_ attributes: [String: String]) -> Bool {
        attributes["recording"] == "true"
    }

    /// The app Jamie shows on its screen share, as its `screen` attribute
    /// names it (stadeum plans/call-canvas.md §6.5): strut's deep link on
    /// the box, `https://strut.<host>/?app=<name>&input=<query>`. Nil while
    /// it shows none (empty), and for anything but an http or https address.
    /// Attributes pass outside the call's encryption: only a link, never
    /// trusted further than `BoxApp` takes it.
    public static func jamieScreen(_ attributes: [String: String]) -> URL? {
        guard let text = attributes["screen"]?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.utf8.count <= 4_096,
              let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return nil }
        return url
    }

    /// The call's summary on the box, built from the `screen` link Jamie
    /// shows while it records: the same app and box, opened on the call
    /// (`call=<job>`, the canvas's deep link for a recorded call and its
    /// summary) in place of `present=<job>`. Nil while Jamie shows no such
    /// link, and for one that names no call. The page shows the notes of a
    /// call still going on, as it shows a finished one.
    public static func jamieSummary(_ attributes: [String: String]) -> URL? {
        guard let screen = jamieScreen(attributes),
              var parts = URLComponents(url: screen, resolvingAgainstBaseURL: false),
              let items = parts.queryItems, let input = items.first(where: { $0.name == "input" })?.value,
              let inner = URLComponents(string: "?" + input),
              let job = inner.queryItems?.first(where: { $0.name == "present" || $0.name == "call" })?.value,
              !job.isEmpty
        else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let value = "call=\(job)".addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        parts.percentEncodedQueryItems = (parts.percentEncodedQueryItems ?? []).map {
            $0.name == "input" ? URLQueryItem(name: "input", value: value) : $0
        }
        return parts.url
    }

    /// Turns Jamie's voice on or off for the whole call:
    /// `{"type":"tts-toggle","enabled":…}`, which sphinx-voice answers by
    /// setting its `tts` attribute. `decode` never reads it as a message.
    public static func voice(on: Bool) -> Data {
        struct Toggle: Encodable {
            let type: String
            let enabled: Bool
        }
        return (try? JSONEncoder().encode(Toggle(type: "tts-toggle", enabled: on))) ?? Data()
    }

    /// Asks Jamie to leave the call: `{"type":"leave"}`, sent to its identity
    /// only. Best effort: a box's Jamie may not listen. `decode` never reads
    /// it as a message.
    public static func leave() -> Data {
        struct Leave: Encodable {
            let type: String
        }
        return (try? JSONEncoder().encode(Leave(type: "leave"))) ?? Data()
    }
}

/// A call's chat as a value: the rows in order, what Jamie is doing, and the
/// rules that keep it bounded and free of repeats. The session owns one.
public struct CallChatLog: Sendable, Equatable {
    /// A row: the message, whether this side sent it and whether it never left.
    public struct Row: Sendable, Equatable, Identifiable {
        public let message: CallChatMessage
        /// Sent from this Mac, so aligned and marked as yours.
        public let isMine: Bool
        /// A send that could not be published; shown as "Not sent" with a retry.
        public var failed = false
        public var id: String { message.id }
    }

    /// The most rows kept; the oldest go first.
    public static let cap = 500

    public private(set) var rows: [Row] = []
    /// Jamie is working: set by a status row, cleared by the next message
    /// from Jamie (or by `stopThinking`).
    public private(set) var jamieThinking = false
    /// Bumped by each status row, so a timer can tell it is for the latest.
    public private(set) var thinkingSerial = 0

    public init() {}

    /// Whether `row` is Jamie's: it has no sender.
    public func isFromJamie(_ row: Row) -> Bool { row.message.isFromJamie }

    /// Adds a message this side sent, at once. False for an id already there.
    @discardableResult
    public mutating func appendLocal(_ message: CallChatMessage) -> Bool {
        append(Row(message: message, isMine: true))
    }

    /// Applies what arrived. Returns the row it added, or nil for a status
    /// row (which sets `jamieThinking`) and a repeated id.
    @discardableResult
    public mutating func receive(_ incoming: CallChatWire.Incoming) -> Row? {
        switch incoming {
        case .status:
            jamieThinking = true
            thinkingSerial += 1
            return nil
        case .message(let message):
            let row = Row(message: message, isMine: false)
            guard append(row) else { return nil }
            if message.isFromJamie { jamieThinking = false }
            return row
        }
    }

    /// Marks a local send failed, or sent again when `failed` is false.
    public mutating func mark(id: String, failed: Bool) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].failed = failed
    }

    /// Drops the thinking line: Jamie left, or it has taken too long.
    /// With `serial`, only if no newer status row came since.
    public mutating func stopThinking(ifSerial serial: Int? = nil) {
        if let serial, serial != thinkingSerial { return }
        jamieThinking = false
    }

    private mutating func append(_ row: Row) -> Bool {
        guard !rows.contains(where: { $0.id == row.id }) else { return false }
        rows.append(row)
        if rows.count > Self.cap { rows.removeFirst(rows.count - Self.cap) }
        return true
    }
}

extension AgentArtifact {
    /// One of strut's own entries (`GET …/runs/:runId/artifacts`, strut's
    /// specs/CALLBACKS.md §4) as a call's chat carries it, beside the
    /// workspace whose strut answered: its handle is resolved against that
    /// workspace, as strut's UI resolves a peer's (`linkOf`,
    /// `peerArtifactPath`). Nil for an entry with no title.
    init?(strutEntry value: JSONValue, workspace: String) {
        self.init(strutEntry: value) { Handle.isPeerID(workspace) ? Self.handle(of: $0, on: workspace) : nil }
    }

    /// One of strut's entries beside the box whose own strut ran it
    /// (`metadata.strut.box`, as `Seller.base` reads it): its handle is what
    /// that box's UI shows (`?artifact=` or `?app=`), on that box.
    init?(strutEntry value: JSONValue, box: URL) {
        self.init(strutEntry: value) { Self.handle(of: $0, on: nil).map { .box(box, $0) } }
    }

    private init?(strutEntry value: JSONValue, handle: ([String: JSONValue]) -> Handle?) {
        guard case .object(let fields) = value, let read = AgentArtifact(value) else { return nil }
        self.init(id: read.id, title: read.title, label: read.label, summary: read.summary, url: read.url,
                  handle: handle(fields))
    }

    /// Where a strut shows the entry: an app by name (and version), or by
    /// its document link; a peer's file by its peer, `via` and job; a
    /// strut-relative url. With `workspace`, on Peel's own strut through
    /// `/peers/<workspace>`; with none, on a box's own strut, where a url
    /// names only one of its own files (`/jobs/…` or `/artifacts/…`). Nil
    /// for a peer's app, which strut's `?app=` cannot name, and anything else.
    private static func handle(of fields: [String: JSONValue], on workspace: String?) -> Handle? {
        func text(_ key: String) -> String? {
            if case .string(let text)? = fields[key], !text.isEmpty { text } else { nil }
        }
        // An org's app is `@<org>/<name>`; a box's is its own, by its name alone.
        let owner = workspace.map { "@\($0)/" } ?? ""
        if case .object(let app)? = fields["app"] {
            guard text("peer") == nil, case .string(let name)? = app["name"], Handle.isAppName(name) else { return nil }
            var pinned = ""
            if case .string(let version)? = app["version"], !version.isEmpty { pinned = "@" + version }
            return Handle(app: owner + name + pinned)
        }
        if let peer = text("peer") {
            guard let job = text("job"), let path = text("path") else { return nil }
            let hops = [workspace, peer, text("via")].compactMap { $0 }
            guard hops.allSatisfy(Handle.isPeerID) else { return nil }
            let file = path.split(separator: "/").map { encoded(String($0)) }.joined(separator: "/")
            return Handle(path: hops.map { "/peers/\($0)" }.joined() + "/jobs/\(encoded(job))/files/" + file)
        }
        if let url = text("url"), url.hasPrefix("/"), !url.hasPrefix("//") {
            if let app = appOfDocument(url) { return Handle(app: owner + app) }
            guard let workspace else { return Handle(path: url).flatMap { $0.peer == nil ? $0 : nil } }
            return Handle(path: "/peers/\(workspace)" + url)
        }
        return nil
    }

    /// An app's document link (`/apps/<name>/<vN>/files/dist/index.html`,
    /// strut's `appDocumentUrl`) as the app, `name[@vN]`, as Hive reads it
    /// (`workspaceAppOfKey`): an entry may name an app by it, with no `app`.
    /// Nil for a name strut would refuse.
    private static func appOfDocument(_ url: String) -> String? {
        guard let match = url.firstMatch(of: #/^/apps/(.+?)(?:/(v\d{1,6}))?/files/dist/index\.html$/#) else { return nil }
        let segments = match.1.split(separator: "/", omittingEmptySubsequences: false).map { $0.removingPercentEncoding }
        guard segments.allSatisfy({ $0 != nil }) else { return nil }
        let name = segments.compactMap { $0 }.joined(separator: "/")
        guard Handle.isAppName(name) else { return nil }
        return match.2.map { "\(name)@\($0)" } ?? name
    }

    /// `value` as one path segment, as `encodeURIComponent` writes it.
    private static func encoded(_ value: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
