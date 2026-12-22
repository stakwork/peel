import CryptoKit
import Foundation

// A strut-run permission: gatekey 1.0 blocks (Mothership's `auth/`), byte
// for byte, with strut-run's own caveats (docs/FORMATS.md, "The chain").
// Each block names the key that signs the next; the organization's policy
// signs the first. Every block's limits apply.

/// What a permission lets its holder do.
enum RunLevel: String, Sendable, CaseIterable { case look, fix, author }

/// A public key as gatekey writes one. Peel checks Ed25519 only: it has no
/// secp256k1 verifier, so a chain through such a key is refused.
struct RunKey: Sendable, Equatable {
    let alg: String
    let key: Data

    static let ed25519 = "ed25519"

    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        alg = try fields.string("alg")
        guard let bytes = [Self.ed25519: 32, "ecdsa-secp256k1-sha256": 33][alg],
              let key = Data(hex: try fields.hex("key", bytes: bytes)) else { throw SignedJSON.Unreadable() }
        self.key = key
        try fields.done()
    }

    func signed(_ message: Data, _ signature: Data?) -> Bool {
        guard alg == Self.ed25519, let signature, signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return key.isValidSignature(signature, for: message)
    }
}

/// Who the first block must be signed by: one key, or so many of several.
struct RunPolicy: Sendable, Equatable {
    let threshold: Int
    let keys: [RunKey]
    let multisig: Bool

    init(_ json: SignedJSON) throws {
        var fields = try SignedFields(json)
        switch try fields.string("type") {
        case "single":
            (multisig, threshold, keys) = (false, 1, [try RunKey(fields.value("key"))])
        case "multisig":
            multisig = true
            threshold = Int(try fields.int("threshold"))
            keys = try fields.value("keys").array.map { try $0.map(RunKey.init) } ?? []
            // The same key twice would count for two people.
            guard threshold >= 1, threshold <= keys.count,
                  !keys.indices.contains(where: { keys[..<$0].contains(keys[$0]) }) else { throw SignedJSON.Unreadable() }
        default: throw SignedJSON.Unreadable()
        }
        try fields.done()
    }

    fileprivate func signed(_ message: Data, _ signature: RunChain.Signature) -> Bool {
        switch signature {
        case .one(let alg, let sig):
            return !multisig && alg == keys[0].alg && keys[0].signed(message, sig)
        case .many(let sigs):
            guard multisig else { return false }
            var valid = Set<Int>(), seen = Set<Int>()
            for sig in sigs where seen.insert(sig.index).inserted && keys.indices.contains(sig.index) {
                if sig.alg == keys[sig.index].alg, keys[sig.index].signed(message, sig.sig) { valid.insert(sig.index) }
            }
            return valid.count >= threshold
        }
    }
}

struct RunChain: Sendable, Equatable {
    enum Signature: Sendable, Equatable {
        struct Part: Sendable, Equatable { let index: Int, alg: String, sig: Data? }
        case one(alg: String, sig: Data?)
        case many([Part])
    }

    struct Block: Sendable, Equatable {
        let json: SignedJSON
        let issued: Date
        let expires: Date
        let who: String
        let servers: [String]
        let levels: Set<RunLevel>
        let workflows: [String]?
        /// The most of each unit one run may use, e.g. `sats`.
        let limits: [String: Int64]
        let nextKey: RunKey
        let signature: Signature
    }

    static let maxBlocks = 16

    let json: SignedJSON
    let organization: String
    let blocks: [Block]

    /// Its structure, strictly; `verify` checks what it says.
    init(_ json: SignedJSON) throws {
        self.json = json
        var fields = try SignedFields(json)
        organization = try fields.string("org_id")
        let list = try fields.value("blocks").array ?? []
        try fields.done()
        guard (1...Self.maxBlocks).contains(list.count) else { throw SignedJSON.Unreadable() }
        blocks = try list.enumerated().map { try Self.block($1, first: $0 == 0) }
    }

    private static func block(_ json: SignedJSON, first: Bool) throws -> Block {
        var fields = try SignedFields(json)
        var caveats = try SignedFields(fields.value("caveats"))
        let nextKey = try RunKey(fields.value("next_key"))
        let signature = try signature(fields.value("sig"), first: first)
        try fields.done()

        _ = try caveats.hex("nonce", bytes: 16)
        let levels = try SignedFields.names(caveats.value("levels")) { RunLevel(rawValue: $0) != nil }.compactMap(RunLevel.init)
        var limits: [String: Int64] = [:]
        if let json = caveats.optional("limits") {
            guard let units = json.object, !units.isEmpty, units.keys.allSatisfy(RunNames.isField) else { throw SignedJSON.Unreadable() }
            limits = try units.mapValues { json in
                guard let most = json.int, most > 0 else { throw SignedJSON.Unreadable() }
                return most
            }
        }
        let block = Block(
            json: json, issued: try caveats.date("iat"), expires: try caveats.date("exp"), who: try caveats.string("who"),
            servers: try SignedFields.names(caveats.value("servers"), RunNames.isName), levels: Set(levels),
            workflows: try caveats.optional("workflows").map { try SignedFields.names($0, RunNames.isName) }, limits: limits,
            nextKey: nextKey, signature: signature
        )
        try caveats.done()
        guard block.expires > block.issued, RunNames.isLabel(block.who) else { throw SignedJSON.Unreadable() }
        return block
    }

    private static func signature(_ json: SignedJSON, first: Bool) throws -> Signature {
        var fields = try SignedFields(json)
        let alg = try fields.string("alg")
        guard alg == "multisig-v1" else {
            let sig = Data(hex: try fields.hex("sig", bytes: 64))
            try fields.done()
            return .one(alg: alg, sig: sig)
        }
        // Only the organization signs together.
        guard first, let parts = try fields.value("sigs").array, parts.count <= 64 else { throw SignedJSON.Unreadable() }
        try fields.done()
        return .many(try parts.map { json in
            var part = try SignedFields(json)
            guard let index = Int(exactly: try part.int("key_index")), index >= 0 else { throw SignedJSON.Unreadable() }
            let read = Signature.Part(index: index, alg: try part.string("alg"), sig: Data(hex: try part.hex("sig", bytes: 64)))
            try part.done()
            return read
        })
    }

    /// gatekey's `BlockSigningBytes`: JCS of the organization, the hash of
    /// the whole block before ("" for the first), the caveats and the next key.
    static func signingBytes(organization: String, previous: SignedJSON?, caveats: SignedJSON, nextKey: SignedJSON) -> Data {
        SignedJSON.object([
            "org_id": .string(organization),
            "prev": .string(previous.map { SHA256.hash(data: $0.canonical).hex } ?? ""),
            "caveats": caveats,
            "next_key": nextKey,
        ]).canonical
    }

    enum Failure: Error, Equatable { case notTrusted, expired }

    /// Every block signed by the key before it, the first by `policy` for
    /// `organization`, and none run out at `now`.
    func verify(organization: String, policy: RunPolicy, now: Date) throws(Failure) {
        guard self.organization.utf8.elementsEqual(organization.utf8) else { throw .notTrusted }
        var previous: Block?
        for block in blocks {
            guard let fields = block.json.object, let caveats = fields["caveats"], let nextKey = fields["next_key"] else { throw .notTrusted }
            let message = Self.signingBytes(organization: organization, previous: previous?.json, caveats: caveats, nextKey: nextKey)
            if let previous {
                guard case .one(let alg, let sig) = block.signature, alg == previous.nextKey.alg,
                      previous.nextKey.signed(message, sig) else { throw .notTrusted }
            } else {
                guard policy.signed(message, block.signature) else { throw .notTrusted }
            }
            previous = block
        }
        guard expires > now else { throw .expired }
        // One from the future, past what two clocks may differ by.
        guard blocks.allSatisfy({ $0.issued <= now.addingTimeInterval(60) }) else { throw .notTrusted }
    }

    /// The first of its blocks to run out.
    var expires: Date { blocks.map(\.expires).min() ?? .distantPast }
    /// The key that signs what this permission allows.
    var holder: RunKey { blocks[blocks.count - 1].nextKey }

    func covers(server: String) -> Bool { blocks.allSatisfy { $0.servers.contains(server) } }
    func allows(_ level: RunLevel) -> Bool { blocks.allSatisfy { $0.levels.contains(level) } }
    func covers(workflow: String) -> Bool { blocks.allSatisfy { $0.workflows?.contains(workflow) ?? true } }
    /// The least any block lets one run use of `unit`; nil for no limit.
    func limit(_ unit: String) -> Int64? { blocks.compactMap { $0.limits[unit] }.min() }
    /// The servers every block covers.
    var servers: [String] { blocks[0].servers.filter(covers(server:)) }
}
