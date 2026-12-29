import CryptoKit
import Foundation

// Baklava, version 1: signed permission, handed on in layers. The
// organization signs the first layer and names who holds it; each holder may
// sign a smaller one on top. An action is one exact thing to do, signed by the
// holder of the last layer. Peel reads grants and actions, and signs actions;
// tokens, revocations and changes of the organization's keys are not here.
// Nothing here knows strut-run: `RunPermission` reads what a layer allows.

/// Why a signed thing does not hold. What does not even read as one throws
/// `SignedJSON.Unreadable` instead.
enum BaklavaRefusal: Error, Equatable {
    /// Not signed by whom it had to be, or not by enough of them.
    case badSignature, notEnough
    case notYet, expired, lastsTooLong
    /// A layer that hands on more than it may, or a key shown to servers
    /// where one that signs is needed.
    case notAllowedToPass, wrongProof
    /// For another organization, app, place, or use.
    case wrongOrganization, wrongApp, wrongPlace, unknownType
}

/// A public key in the one form Baklava has for it. Peel takes `ed25519` and
/// `p256`: it has no verifier for `secp256k1`, and a key it can't check
/// refuses whatever names it.
struct BaklavaKey: Sendable, Equatable {
    enum Alg: String, Sendable { case ed25519, p256 }

    let alg: Alg
    /// Lowercase hex, which is also what a signature is `by`.
    let hex: String
    private let bytes: Data

    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        guard let alg = Alg(rawValue: try fields.string("alg")) else { throw SignedJSON.Unreadable() }
        let hex = try fields.hex("key", bytes: alg == .ed25519 ? 32 : 33)
        try fields.done()
        guard let bytes = Data(hex: hex) else { throw SignedJSON.Unreadable() }
        switch alg {
        case .ed25519: guard Ed25519Form.isStrong(bytes) else { throw SignedJSON.Unreadable() }
        case .p256:
            guard let key = try? P256.Signing.PublicKey(compressedRepresentation: bytes),
                  key.compressedRepresentation == bytes else { throw SignedJSON.Unreadable() }
        }
        (self.alg, self.hex, self.bytes) = (alg, hex, bytes)
    }

    func isEd25519(_ key: Data) -> Bool { alg == .ed25519 && bytes == key }

    /// Whether this key made `signature` over `message`, in the one form a
    /// signature may have.
    func signed(_ message: Data, _ signature: Data) -> Bool {
        guard signature.count == 64 else { return false }
        switch alg {
        case .ed25519:
            guard Ed25519Form.isStrong(signature.prefix(32)), Ed25519Form.isBelowOrder(signature.suffix(32)),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes) else { return false }
            return key.isValidSignature(signature, for: message)
        case .p256:
            // The lower of the two `s` a signature can have.
            guard !Self.p256HalfOrder.lexicographicallyPrecedes(signature.suffix(32)),
                  let key = try? P256.Signing.PublicKey(compressedRepresentation: bytes),
                  let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
            return key.isValidSignature(signature, for: message)
        }
    }

    /// (n - 1) / 2, the highest byte first.
    private static let p256HalfOrder = Data(hex: "7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")!
}

/// What Baklava asks of Ed25519 beyond the library's own check, which takes
/// points of small order: under such a key one signature can fit any message.
private enum Ed25519Form {
    /// The `y` of every point of small order, the lowest byte first, without
    /// the top bit, which is the sign of `x`.
    private static let weak: Set<Data> = Set([
        String(repeating: "00", count: 32),
        "01" + String(repeating: "00", count: 31),
        "ec" + String(repeating: "ff", count: 30) + "7f",
        "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
    ].map { Data(hex: $0)! })
    /// 2^252 + 27742317777372353535851937790883648493, the highest byte first.
    private static let order = Data(hex: "1000000000000000000000000000000014def9dea2f79cd65812631a5cf5d3ed")!

    /// A point in its shortest form, and not one of small order.
    static func isStrong(_ point: Data) -> Bool {
        var y = [UInt8](point)
        guard y.count == 32 else { return false }
        y[31] &= 0x7F
        // Not below 2^255 - 19: a second spelling of a smaller one.
        let past = y[31] == 0x7F && y[1..<31].allSatisfy { $0 == 0xFF } && y[0] >= 0xED
        return !past && !weak.contains(Data(y))
    }

    static func isBelowOrder(_ scalar: Data) -> Bool {
        Data(scalar.reversed()).lexicographicallyPrecedes(order)
    }
}

/// Who must sign: a key, or so many of a group, whose members may be groups of
/// keys themselves.
indirect enum BaklavaSigner: Sendable, Equatable {
    case key(BaklavaKey)
    case group(need: Int, of: [BaklavaSigner])

    init(_ json: SignedJSON) throws {
        self = try Self.read(json, above: 0)
        let names = keys.map(\.hex)
        // The same key twice would count for two people.
        guard names.count <= 32, Set(names).count == names.count else { throw SignedJSON.Unreadable() }
    }

    private static func read(_ json: SignedJSON, above: Int) throws -> BaklavaSigner {
        guard json.object?["need"] != nil else { return .key(try BaklavaKey(json)) }
        var fields = try SignedFields(json)
        let need = try fields.int("need")
        guard above < 2, let of = try fields.value("of").array, (1...16).contains(of.count),
              (1...Int64(of.count)).contains(need) else { throw SignedJSON.Unreadable() }
        try fields.done()
        return .group(need: Int(need), of: try of.map { try read($0, above: above + 1) })
    }

    var keys: [BaklavaKey] {
        switch self {
        case .key(let key): [key]
        case .group(_, let of): of.flatMap(\.keys)
        }
    }

    func names(_ key: BaklavaKey) -> Bool { keys.contains { $0.hex == key.hex } }

    /// Whether signatures by these keys are enough.
    func isSatisfied(by signed: Set<String>) -> Bool {
        switch self {
        case .key(let key): signed.contains(key.hex)
        case .group(let need, let of): of.count { $0.isSatisfied(by: signed) } >= need
        }
    }

    /// Every signature good and by a key in here, and enough of them. One bad
    /// one refuses all, even beside enough good ones.
    func check(_ message: Data, _ signatures: BaklavaSignatures) throws(BaklavaRefusal) {
        for each in signatures.list {
            guard let key = keys.first(where: { $0.hex == each.by }), key.signed(message, each.signature) else { throw .badSignature }
        }
        guard isSatisfied(by: Set(signatures.list.map(\.by))) else { throw .notEnough }
    }
}

/// `[{ "by", "sig" }]`, sorted by key, no key twice.
struct BaklavaSignatures: Sendable, Equatable {
    struct One: Sendable, Equatable { let by: String, signature: Data }
    let list: [One]

    init(_ json: SignedJSON) throws {
        guard let items = json.array else { throw SignedJSON.Unreadable() }
        list = try items.map { item in
            var fields = try SignedFields(item)
            let (by, signature) = (try fields.hex("by"), try fields.hex("sig"))
            try fields.done()
            return One(by: by, signature: Data(hex: signature) ?? Data())
        }
        guard zip(list, list.dropFirst()).allSatisfy({ $0.by < $1.by }) else { throw SignedJSON.Unreadable() }
    }

    init(by key: Data, _ signature: Data) { list = [One(by: key.hex, signature: signature)] }

    var json: SignedJSON {
        .array(list.map { .object(["by": .string($0.by), "sig": .string($0.signature.hex)]) })
    }
}

/// When a layer or an action is good, in unix seconds.
struct BaklavaTimes: Sendable, Equatable {
    /// How far `from` may be ahead of this clock. `until` gets nothing.
    static let ahead: Int64 = 60

    let from: Int64
    let until: Int64

    init(_ fields: inout SignedFields) throws {
        from = try fields.int("from")
        until = try fields.int("until")
        guard from >= 0, until > from else { throw SignedJSON.Unreadable() }
    }

    func check(at now: Date) throws(BaklavaRefusal) {
        let now = Int64(now.timeIntervalSince1970.rounded(.down))
        guard now < until else { throw .expired }
        guard from <= now + Self.ahead else { throw .notYet }
    }

    var end: Date { Date(timeIntervalSince1970: TimeInterval(until)) }
}

enum Baklava {
    /// What a signature of this `kind` is over. Its SHA-256 is the thing's id.
    static func message(_ kind: String, _ content: SignedJSON) -> Data {
        Data("baklava/v1/\(kind)\n".utf8) + content.canonical
    }

    static func id(_ message: Data) -> String { SHA256.hash(data: message).hex }

    /// Baklava's own names: an organization, an app, a place, a type.
    static func isName(_ text: String) -> Bool { text.wholeMatch(of: /[a-z0-9][a-z0-9._\-]{0,63}/) != nil }
}

/// An organization, an app and a stack of layers. Not a secret, and by itself
/// not permission: an action under it shows who holds it.
struct BaklavaGrant: Sendable, Equatable {
    struct Layer: Sendable, Equatable {
        let id: String
        let times: BaklavaTimes
        let holder: BaklavaSigner
        /// The holder shows the key itself, and signs no actions with it.
        let carries: Bool
        let pass: Int64
        /// The app's own.
        let terms: SignedJSON
        fileprivate let message: Data
        fileprivate let signatures: BaklavaSignatures
    }

    let json: SignedJSON
    let organization: String
    let app: String
    /// Never empty; the organization's own first.
    let layers: [Layer]

    var last: Layer { layers[layers.count - 1] }

    /// Its shape, and that each layer may stand on the one before.
    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        guard try fields.int("v") == 1 else { throw SignedJSON.Unreadable() }
        let (organization, app) = (try fields.string("org"), try fields.string("app"))
        guard Baklava.isName(organization), Baklava.isName(app), let list = try fields.value("layers").array,
              (1...16).contains(list.count) else { throw SignedJSON.Unreadable() }
        try fields.done()
        var layers: [Layer] = []
        for json in list {
            layers.append(try Self.layer(json, organization: organization, app: app, on: layers))
        }
        (self.json, self.organization, self.app, self.layers) = (json, organization, app, layers)
    }

    private static func layer(_ json: SignedJSON, organization: String, app: String, on below: [Layer]) throws -> Layer {
        var fields = try SignedFields(json)
        _ = try fields.hex("nonce", bytes: 16)
        let times = try BaklavaTimes(&fields)
        let holder = try BaklavaSigner(fields.value("holder"))
        let proof = try fields.string("proof"), pass = try fields.int("pass"), terms = try fields.value("terms")
        let signatures = try BaklavaSignatures(fields.value("sigs"))
        try fields.done()
        guard (0...15).contains(pass), terms.object != nil, var content = json.object else { throw SignedJSON.Unreadable() }
        guard proof == "sign" || proof == "carry" else { throw BaklavaRefusal.wrongProof }
        let carries = proof == "carry"
        if carries {
            // Made for this one layer: whoever is shown it could else act
            // from the layer that names it too.
            guard case .key(let key) = holder, !below.contains(where: { $0.holder.names(key) }) else { throw BaklavaRefusal.wrongProof }
        }
        if let before = below.last {
            guard pass < before.pass else { throw BaklavaRefusal.notAllowedToPass }
            guard carries || !before.carries else { throw BaklavaRefusal.wrongProof }
        }
        content["sigs"] = nil
        let message = Baklava.message("layer", .object([
            "v": .int(1), "org": .string(organization), "app": .string(app),
            "prev": .string(below.last?.id ?? ""), "layer": .object(content),
        ]))
        return Layer(id: Baklava.id(message), times: times, holder: holder, carries: carries, pass: pass, terms: terms,
                     message: message, signatures: signatures)
    }

    /// Every layer signed by the holder of the one before, the first by the
    /// organization, and each good at `now`.
    func check(_ trust: BaklavaTrust, app: String, now: Date) throws(BaklavaRefusal) {
        guard organization == trust.organization else { throw .wrongOrganization }
        guard self.app == app else { throw .wrongApp }
        var signer = trust.grants
        for layer in layers {
            try signer.check(layer.message, layer.signatures)
            signer = layer.holder
        }
        for layer in layers {
            if layer.carries, layer.holder.keys.contains(where: { trust.grants.names($0) || trust.changes.names($0) }) { throw .wrongProof }
            try layer.times.check(at: now)
        }
    }

    /// The first of its layers to end.
    var expires: Date { layers.map(\.times.end).min() ?? .distantPast }
}

/// An organization's trust record: whose signatures count. Put here by hand,
/// so it carries none itself.
struct BaklavaTrust: Sendable, Equatable {
    let organization: String
    /// Signs first layers.
    let grants: BaklavaSigner
    /// Signs only the next record, which Peel does not take: paste it instead.
    let changes: BaklavaSigner
    /// What a runner says it obeys, by this name of it.
    let id: String
    /// Counts an organization's records, and the id of the one before; "" in the first.
    private let seq: Int64
    private let prev: String

    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        organization = try fields.string("org")
        let version = try fields.int("v")
        seq = try fields.int("seq")
        // The first record has none before it, every other the id of one.
        let first = json.object?["prev"] == .string("")
        prev = first ? "" : try fields.hex("prev", bytes: 32)
        if first { _ = try fields.value("prev") }
        grants = try BaklavaSigner(fields.value("grants"))
        changes = try BaklavaSigner(fields.value("changes"))
        id = Baklava.id(Baklava.message("root", json))
        try fields.done()
        guard version == 1, Baklava.isName(organization), seq >= 1, (seq == 1) == first else { throw SignedJSON.Unreadable() }
    }

    /// Whether what one organization's people grant could count under both
    /// records. Its name alone says little: anyone may pick the same one.
    /// Says yes where it can't be told.
    func isMistakable(for other: BaklavaTrust) -> Bool {
        guard organization == other.organization else { return false }
        let both = Set(grants.keys.map(\.hex)).intersection(other.grants.keys.map(\.hex))
        if grants.isSatisfied(by: both), other.grants.isSatisfied(by: both) { return true }
        // One organization before and after it changed its keys: whoever has the
        // old record here may obey the new one by now. Each names only the one before.
        let (old, new) = seq < other.seq ? (self, other) : (other, self)
        return new.seq == old.seq + 1 ? new.prev == old.id : new.seq > old.seq
    }
}

/// One exact thing to do, sent with the grant it is signed under.
struct BaklavaAction: Sendable, Equatable {
    /// The last layer's id.
    let grant: String
    /// Who it is for.
    let place: String
    let type: String
    let id: String
    let times: BaklavaTimes
    /// The app's own.
    let body: SignedJSON
    private let message: Data
    private let signatures: BaklavaSignatures

    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        guard try fields.int("v") == 1 else { throw SignedJSON.Unreadable() }
        grant = try fields.hex("grant", bytes: 32)
        place = try fields.string("at")
        type = try fields.string("type")
        id = try fields.hex("id", bytes: 16)
        times = try BaklavaTimes(&fields)
        body = try fields.value("body")
        signatures = try BaklavaSignatures(fields.value("sigs"))
        try fields.done()
        guard Baklava.isName(place), Baklava.isName(type), body.object != nil, var content = json.object else { throw SignedJSON.Unreadable() }
        content["sigs"] = nil
        message = Baklava.message("action", .object(content))
    }

    /// Signed by the holder of `grant`'s last layer, for `place`, as `type`,
    /// good at `now` and for no more than `most` seconds. The grant itself is
    /// checked apart (`BaklavaGrant.check`).
    func check(under grant: BaklavaGrant, place: String, type: String, most: Int64, now: Date) throws(BaklavaRefusal) {
        guard !grant.last.carries else { throw .wrongProof }
        guard self.grant == grant.last.id else { throw .badSignature }
        guard self.place == place else { throw .wrongPlace }
        guard self.type == type else { throw .unknownType }
        try times.check(at: now)
        guard times.until - times.from <= most else { throw .lastsTooLong }
        try grant.last.holder.check(message, signatures)
    }

    /// What a new one says, before anybody signed it.
    static func content(under grant: BaklavaGrant, place: String, type: String, id: String, from: Int64, until: Int64,
                        body: SignedJSON) -> SignedJSON {
        .object([
            "v": .int(1), "grant": .string(grant.last.id), "at": .string(place), "type": .string(type), "id": .string(id),
            "from": .int(from), "until": .int(until), "body": body,
        ])
    }

    /// `{ "action", "grant" }`, as it is sent and stored.
    static func sent(_ content: SignedJSON, signed: BaklavaSignatures, under grant: BaklavaGrant) -> SignedJSON {
        guard case .object(var action) = content else { return content }
        action["sigs"] = signed.json
        return .object(["action": .object(action), "grant": grant.json])
    }
}
