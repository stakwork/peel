import Foundation

/// What an app sets a server up with: its `server.json` (strut-rs's
/// docs/PACKAGES.md). All Peel knows of a kind of server, and the maker's own
/// word. Read strictly: part of it goes in a line the person pastes in a
/// shell, and part of it is what they approve.
public struct ServerFile: Sendable, Equatable {
    /// One secret the server makes for itself, and what it may do.
    struct Pass: Sendable, Equatable {
        let name: String
        let steps: [String]
        /// The package's own: compared, never read.
        let limits: SignedJSON

        /// Its steps and limits as one text: every limit holds, each by any one of its parts.
        var bounds: String {
            let all: [String] = limits.array?.map { limit in
                guard let parts = limit.array, parts.allSatisfy({ $0.string != nil }) else { return Self.text(limit) }
                return parts.compactMap(\.string).joined(separator: " | ")
            } ?? [Self.text(limits)]
            return TextLine.block((steps + all).joined(separator: "\n"), max: .max)
        }

        private static func text(_ json: SignedJSON) -> String { String(decoding: json.canonical, as: UTF8.self) }
        let can: String
    }

    let json: SignedJSON
    /// Safe between the line's single quotes.
    let url: String
    let sha256: String
    /// Where it downloads from.
    public let host: String
    /// The whole address, as the line has it.
    public var address: String { url }
    let passes: [Pass]
    /// Each workflow's body, but for its version.
    let workflows: [[String: SignedJSON]]
    let actions: [RunAction]

    /// What the person reads before they approve, in the maker's words.
    public var can: [String] { passes.map(\.can) }

    /// `kept` is one approved here before: it is not held to what was refused only since (`RunAction`).
    init(_ json: SignedJSON, kept: Bool = false) throws {
        var fields = try SignedFields(json)
        url = try fields.string("url")
        sha256 = try fields.hex("sha256", bytes: 32)
        guard let list = try fields.value("workflows").array, let passes = try fields.value("passes").array,
              list.count <= 32, (1...32).contains(passes.count) else { throw SignedJSON.Unreadable() }
        try fields.done()
        // Nothing a shell would read, no name or password, and no query.
        guard url.utf8.count <= 1000, let match = url.wholeMatch(of: /https:\/\/([a-z0-9][a-z0-9.\-]{0,252})(:[0-9]{1,5})?(\/[A-Za-z0-9._~%+\-]+)+/),
              URL(string: url)?.host == String(match.1) else { throw SignedJSON.Unreadable() }
        host = String(match.1)

        self.passes = try passes.map { json in
            var fields = try SignedFields(json)
            let pass = Pass(name: try fields.string("name"), steps: try SignedFields.names(fields.value("steps"), RunNames.isStep),
                            limits: try fields.value("limits"), can: try fields.string("can"))
            try fields.done()
            guard RunNames.isName(pass.name), pass.can.utf8.count <= 300, kept || !TextLine.isBlank(pass.can), !TextLine.hides(pass.can) else { throw SignedJSON.Unreadable() }
            return pass
        }
        workflows = try list.map { json in
            guard let body = json.object, body["version"] == nil, json.isMessage else { throw SignedJSON.Unreadable() }
            return body
        }
        actions = try workflows.map { body in
            try RunAction(.object(body.merging(["version": .int(1)]) { $1 }), kept: kept)
        }
        guard Set(self.passes.map(\.name)).count == passes.count, Set(actions.map(\.name)).count == list.count else { throw SignedJSON.Unreadable() }
        self.json = json
    }

    /// The one in an app's file, read by strut as `digest`. Nil when it
    /// brings none.
    public init?(app: Data, digest: String) throws(ServerProblem) {
        let zip: PackageZip
        do { zip = try PackageZip(app) } catch { throw .badFile }
        // Two readers that see two different files: neither is believed.
        guard zip.digest == digest else { throw .badFile }
        guard let file = zip.serverFile else { return nil }
        do { self = try ServerFile(SignedJSON(file)) } catch { throw .badFile }
    }

    /// Whether a server set up with `other` is this one but for its workflows:
    /// then nothing has to be pasted on it again.
    func runsOn(_ other: ServerFile) -> Bool { url == other.url && sha256 == other.sha256 && passes == other.passes }
}

/// The address a person types for their server, `example.com` or with a port.
public struct ServerPlace: Sendable, Equatable {
    static let usualPort = 51820
    let host: String
    public let port: Int

    /// As the line and the code have it.
    public var text: String { "\(host):\(port)" }

    /// Nil for anything but a name or an IPv4 address, and a port.
    public init?(_ typed: String) {
        guard let match = typed.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .wholeMatch(of: /([a-z0-9](?:[a-z0-9.\-]{0,251}[a-z0-9])?)(?::([0-9]{1,5}))?/) else { return nil }
        let port = match.2.map { Int($0) ?? 0 } ?? Self.usualPort
        guard !match.1.contains(".."), (1...65_535).contains(port), match.2.map({ $0 == String(port) }) ?? true else { return nil }
        host = String(match.1)
        self.port = port
    }
}
