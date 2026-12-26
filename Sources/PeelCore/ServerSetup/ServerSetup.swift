import CryptoKit
import Foundation

/// A server set up from this Mac (docs/server-setup.md): what the line was
/// made from, what was approved, and what the server has yet to get. It is
/// kept at every step (`Profile.serverSetup`), so a setup goes on where Peel
/// was quit. No secret in it: the owner's key is `Profile.serverOwner`, the
/// tunnel's key and the server's code are PeelAgent's `KeptServer`.
public struct ServerSetup: Codable, Sendable, Equatable {
    /// What one Touch ID approves lasts this long.
    static let lasts: Int64 = 90 * 86_400
    /// How long before its end Renew shows.
    static let renews: TimeInterval = 14 * 86_400

    /// What was approved, and for which server.
    struct Approved: Codable, Equatable {
        /// By the name and key in its code: a server that was here before keeps its name.
        let server: String
        let signKey: String
        let file: Data
        let grant: Data
        /// The body last signed at each place (`workflows/watch`, `macs`).
        var bodies: [String: Data]
        /// The workflows an update left out, by place: each goes on until what allowed it ends.
        /// None in a record from before this was kept.
        var dropped: [String: Dropped]?

        struct Dropped: Codable, Equatable {
            let body: Data
            let until: Date
        }
    }

    /// The app it is for, as strut names it.
    public let package: String
    /// Its `server.json`.
    private(set) var file: Data
    /// Where the person said the server is, `example.com:51820`.
    public let place: String
    let name: String
    /// The owner's public key.
    let owner: Data
    /// This Mac's public key for the tunnel.
    let mac: String
    let trust: Data
    /// The line is yet to be pasted on the server, or its code here.
    public private(set) var needsCode = true
    /// A code came since the last approval: whatever server it is of, and
    /// whatever that one still has, is approved again.
    private var needsApproval = false
    private(set) var approved: Approved?
    /// Signed, and not on the server yet, by its key there.
    private(set) var unsent: [String: Data] = [:]
    /// The SHA-256 of the app's file while the app is yet to be added.
    public var waitingApp: String?
    /// Who was taken off the list, name by key, while the server has not said it has that list.
    private var leaving: [String: String] = [:]
    /// When the last of them was taken off.
    private var leavingSince: Date?
    /// The requests approved here (`RunStore.approved`).
    private(set) var requests: [String] = []

    /// Remembers a request approved on its store.
    public mutating func noteApproved(_ store: RunStore) { requests = store.approved }

    public enum Stage: Equatable, Sendable { case line, approve, send, app, done }

    public var stage: Stage {
        if needsCode { return .line }
        if needsApproval || approved?.file != file { return .approve }
        if !unsent.isEmpty { return .send }
        return waitingApp == nil ? .done : .app
    }

    public init(package: String, file: ServerFile, place: ServerPlace, owner: Data, mac: String) {
        self.package = package
        self.file = file.json.canonical
        self.place = place.text
        name = RunNames.slug(String(package.split(separator: "/").last ?? "")) ?? "server"
        self.owner = owner
        self.mac = mac
        let key = Self.signer(owner)
        trust = SignedJSON.object(["v": .int(1), "org": .string("peel-\(owner.hex.prefix(8))"), "seq": .int(1), "prev": .string(""),
                                   "grants": key, "changes": key]).canonical
    }

    static func signer(_ key: Data) -> SignedJSON { .object(["alg": .string("ed25519"), "key": .string(key.hex)]) }

    /// The app's next version. The line has to be pasted again only if what
    /// it installs, or what the server may do, is another.
    public mutating func update(to new: ServerFile) {
        if serverFile?.runsOn(new) != true { needsCode = true }
        file = new.json.canonical
    }

    public var serverFile: ServerFile? { try? ServerFile(SignedJSON(file), kept: true) }

    /// The one line to paste on the server, as strut-rs's docs/FORMATS.md has
    /// it. Every value in it was held to a form with nothing a shell would
    /// read, when it was typed or read (`ServerFile`, `ServerPlace`).
    public var line: String? {
        guard let file = serverFile, let trust = try? SignedJSON(trust) else { return nil }
        let text = AuthenticatorCrypto.base64URLEncodeNoPad(SignedJSON.object([
            "v": .int(1), "server": .string(name), "endpoint": .string(place), "trust": trust,
            "mac": .object(["name": .string(RunNames.ownMac), "key": .string(mac)]),
        ]).canonical)
        return "mkdir -p ~/strut-run && cd ~/strut-run && curl -fsSLo server.tar.gz '\(file.url)' && echo '\(file.sha256)  server.tar.gz' | sha256sum -c - && tar -xzf server.tar.gz && ./setup \(text)"
    }

    /// The code came back, for the address that was typed.
    public mutating func take(codeFor place: String) throws(ServerProblem) {
        guard place == self.place else { throw .otherAddress(place) }
        needsCode = false
        needsApproval = true
    }

    /// The code did not work out: back to the line.
    public mutating func askForCode() { needsCode = true }

    /// Leaves an update, or a line shown again, as if it was never begun.
    /// False when nothing was approved for the code there is now: then there
    /// is nothing to go back to.
    public mutating func cancel() -> Bool {
        guard canCancel, let approved else { return false }
        (file, needsCode, waitingApp) = (approved.file, false, nil)
        return true
    }

    public var canCancel: Bool { approved != nil && !needsApproval }

    /// Whether `new`, of the same app, is anything but what was approved and is in use.
    public func hasNews(_ new: ServerFile) -> Bool {
        let new = new.json.canonical
        return needsCode || needsApproval || file != new || approved?.file != new
    }

    /// Whether something was approved for the server with this name and key.
    public func approves(server: String, signKey: String) -> Bool { approved?.server == server && approved?.signKey == signKey }

    // MARK: What was approved

    /// When it runs out; nil before anything was approved.
    public var ends: Date? { approved.flatMap { try? RunPermission(SignedJSON($0.grant)).expires } }

    /// Whether it is time to renew, or past it.
    public func hasEnded(at now: Date = Date()) -> Bool { ends.map { $0 <= now } ?? false }

    public func needsRenewal(at now: Date = Date()) -> Bool { ends.map { $0.timeIntervalSince(now) <= Self.renews } ?? false }

    /// Keeps what was just signed, before any of it is sent: sent again as it
    /// is, and its versions are never used for anything else.
    mutating func keep(_ approved: Approved, unsent: [String: Data]) {
        let before = people
        if self.approved.map({ $0.server == approved.server && $0.signKey == approved.signKey }) == false {
            // Another server: nobody was ever on its list, and nothing is still to be sent there.
            (leaving, self.unsent) = ([:], [:])
            self.approved = nil
        }
        let same = self.approved != nil
        self.approved = approved
        needsApproval = false
        let waiting = Set(leaving.keys)
        for person in before where same { leaving[person.key] = person.name }
        for person in people { leaving[person.key] = nil }
        if !Set(leaving.keys).isSubset(of: waiting) { leavingSince = Date() }
        self.unsent.merge(unsent) { $1 }
    }

    public mutating func keep(_ signed: ServerSigning.Signed) { keep(signed.approved, unsent: signed.objects) }

    /// Sends what the server has yet to get. Throws at the first it does not take.
    public func send(to store: RunStore, sent: @MainActor (String) throws -> Void) async throws {
        for (key, data) in unsent.sorted(by: { $0.key < $1.key }) {
            do { try await store.put(key, data) } catch { throw problem(error) }
            try await sent(key)
        }
    }

    public var hasUnsent: Bool { !unsent.isEmpty }

    public mutating func noteSent(_ key: String) { unsent[key] = nil }

    /// The server's objects, through Peel's own tunnel to it. With no
    /// permission in it until one was approved: then it signs for nothing.
    public func store(through door: RunStore.Door?) -> RunStore {
        RunStore(trustJSON: trust, grantJSON: approved?.grant ?? Data(), approved: requests).through(door)
    }

    /// A store's failure in this screen's words.
    func problem(_ error: RunProblem) -> any Error {
        switch error {
        case .storeFailed(nil): ServerPlace(place).map(ServerProblem.noAnswer) ?? .failed
        case .storeFailed(401), .storeFailed(403): ServerProblem.refused
        case .storeFailed: ServerProblem.failed
        default: error
        }
    }

    // MARK: Keeping it

    /// The one kept; nil for none. Throws for one that can't be read now.
    public static func read(_ item: any SecretItem) throws -> ServerSetup? {
        try item.read().map { try JSONDecoder().decode(ServerSetup.self, from: $0) }
    }

    public func write(to item: any SecretItem) throws { try item.write(JSONEncoder().encode(self)) }
}

/// One Mac let in by the owner, beside the one that set the server up.
public struct ServerPerson: Sendable, Equatable, Identifiable {
    /// The last number of its address there.
    static let hosts: ClosedRange<Int64> = 100...254

    public let name: String
    /// Its public key for the tunnel.
    public let key: String
    let host: Int64
    public var id: String { key }
    /// Its address in the tunnel.
    public var address: String { "10.77.0.\(host)" }

    var json: SignedJSON { .object(["name": .string(name), "key": .string(key), "host": .int(host)]) }

    init(name: String, key: String, host: Int64) { (self.name, self.key, self.host) = (name, key, host) }

    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        self.init(name: try fields.string("name"), key: try fields.string("key"), host: try fields.int("host"))
        try fields.done()
        guard RunNames.isName(name), Self.isKey(key), Self.hosts.contains(host) else { throw SignedJSON.Unreadable() }
    }

    /// A WireGuard public key, in its one spelling.
    static func isKey(_ text: String) -> Bool {
        guard let key = Data(base64Encoded: text) else { return false }
        return key.count == 32 && key.base64EncodedString() == text && key.contains { $0 != 0 }
    }

    /// The tunnel's half of the key another Mac shows, `<key>:<the one it
    /// approves with>`, or that half alone. The other is of no use here:
    /// someone let in this way only looks.
    static func read(_ text: String) -> String? {
        let parts = text.filter { !$0.isWhitespace }.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard let key = parts.first, isKey(key) else { return nil }
        return parts.count == 1 || parts.count == 2 && parts[1].wholeMatch(of: /[0-9a-f]{64}/) != nil ? key : nil
    }
}

extension ServerSetup {
    /// Who may use the server, but for this Mac: the list last approved.
    public var people: [ServerPerson] {
        guard let body = approved?.bodies["macs"], let list = try? SignedJSON(body).object?["macs"]?.array else { return [] }
        return list.compactMap { try? ServerPerson($0) }
    }

    /// Takes `person` off once all of it has ended: nobody gets in any more,
    /// and the next Renew signs the list without them.
    public mutating func drop(_ person: ServerPerson) throws {
        guard hasEnded(), let body = approved?.bodies["macs"], let version = try SignedJSON(body).object?["version"]?.int else { throw ServerProblem.notASetup }
        let left = people.filter { $0.key != person.key }
        approved?.bodies["macs"] = SignedJSON.object(["version": .int(version + 1), "macs": .array(left.map(\.json))]).canonical
        // The server may still let them in: its clock may not be this one's, and
        // while its program is stopped the last list stays.
        leaving[person.key] = person.name
        leavingSince = Date()
        unsent = unsent.filter { !$0.key.hasSuffix("/macs.json") }
    }

    /// Someone taken off it who may still get in.
    public struct Leaving: Equatable, Sendable, Identifiable {
        public let name: String
        let key: String
        public var id: String { key }

        /// What takes them off on the server itself, by key: a name there can be
        /// nobody's by now, or another's. The key goes on the server's list of who
        /// stays out, and off its list of who was let in by hand, which keeps the
        /// rest. A list that can't be read (`grep` says 2 or more) stops it before anything
        /// is changed: an empty one in its place would keep this Mac out too. A full disk
        /// writes less and says nothing, so the new list counts only once it reads back
        /// whole. Nothing in a key a shell would read (`notOutYet`).
        public var command: String {
            "cd ~/strut-run && docker compose exec door sh -c 'umask 077; "
                + "k=$(grep -vF \" \(key) \" /tunnel/macs); [ $? -lt 2 ] || exit 1; "
                + "echo \(key) >>/tunnel/out; echo \"$k\" | grep . >/tunnel/macs.new; "
                + "[ \"$k\" = \"$(cat /tunnel/macs.new)\" ] && mv /tunnel/macs.new /tunnel/macs; "
                + "wg set wg0 peer \(key) remove'"
        }
    }

    /// By keys only, and never this Mac's own: each goes into a command, and what was kept may be damaged.
    public var notOutYet: [Leaving] {
        leaving.filter { ServerPerson.isKey($0.key) && $0.key != mac }.map { Leaving(name: $1, key: $0) }.sorted { ($0.name, $0.key) < ($1.name, $1.key) }
    }

    /// When to stop waiting for the server to say so: the program that hands
    /// it the list may be holding it back. Past the end there is no new list to
    /// wait for, and a clock set back makes nobody wait longer.
    public func outBy(at now: Date = Date()) -> Date {
        guard let leavingSince, leavingSince <= now, !hasEnded(at: now) else { return .distantPast }
        return leavingSince.addingTimeInterval(120)
    }

    /// How far the server's clock may be behind this one. Further, and it only
    /// takes longer: the server says it anew every hour, with the time.
    static let clocksApart: TimeInterval = 300

    /// The server said, in its own signed words of `at`, that it has the list
    /// of this `version`. Words from before anyone was taken off don't count:
    /// the program that hands them over could show those again.
    mutating func noteList(_ version: Int64, at: Date?, now: Date = Date()) {
        guard let body = approved?.bodies["macs"], let ours = try? SignedJSON(body).object?["version"]?.int, version >= ours,
              let at, at >= min(leavingSince ?? .distantPast, now).addingTimeInterval(-Self.clocksApart) else { return }
        leaving = [:]
    }

    /// Asks the server which list it has, for `notOutYet`.
    public func askingForList(on store: RunStore) async throws -> ServerSetup {
        guard let approved else { return self }
        let list = try await self.list(server: approved.server, signKey: approved.signKey) { key throws(RunProblem) in try await store.get(key) }
        var next = self
        next.noteList(list.version, at: list.at)
        return next
    }

    /// The list with one more on it.
    public func adding(_ text: String, name typed: String) throws(ServerProblem) -> [ServerPerson] {
        guard let key = ServerPerson.read(text) else { throw .badKey }
        guard key != mac, !people.contains(where: { $0.key == key }) else { throw .keyTaken }
        guard let name = RunNames.slug(typed) else { throw .badName }
        guard !RunNames.isOwnMac(name) else { throw .ownName }
        guard !people.contains(where: { $0.name == name }) else { throw .nameTaken }
        guard let host = ServerPerson.hosts.first(where: { host in !people.contains { $0.host == host } }) else { throw .full }
        return people + [ServerPerson(name: name, key: key, host: host)]
    }
}

extension RunNames {
    /// This Mac's name on the server, and with a number where another had it before.
    static let ownMac = "my-mac"
    static func isOwnMac(_ name: String) -> Bool { name.wholeMatch(of: /my-mac(-[0-9]+)?/) != nil }

    /// `typed` as a name the server takes, `ana-maria` for "Ana María"; nil when nothing is left of it.
    static func slug(_ typed: String) -> String? {
        let plain = (typed.applyingTransform(.toLatin, reverse: false) ?? typed).folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .lowercased().replacing(/['’ʹʼ]/, with: "")
        let name = String(plain.replacing(/[^a-z0-9]+/, with: "-").trimmingPrefix("-").prefix(40))
        let trimmed = name.hasSuffix("-") ? String(name.dropLast()) : name
        return isName(trimmed) ? trimmed : nil
    }
}
