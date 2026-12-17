import CryptoKit
import Foundation

/// One 2FA authenticator entry stored in the hardware-backed local vault and
/// synced across devices via inner AES-256-GCM sealing inside `/preferences`.
/// Holds a live TOTP secret, so its description and mirror never print it.
public struct AuthenticatorEntry: Sendable, Equatable, Identifiable, Codable,
                                  CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let id: String
    public var issuer: String
    public var account: String
    /// Canonical uppercase unpadded RFC 4648 Base32 secret.
    public var secret: String
    public var algorithm: TOTPAlgorithm
    public var digits: Int
    public var period: Int
    public let createdAt: Int64
    public var updatedAt: Int64

    public init(
        id: String,
        issuer: String,
        account: String,
        secret: String,
        algorithm: TOTPAlgorithm = .sha1,
        digits: Int = 6,
        period: Int = 30,
        createdAt: Int64,
        updatedAt: Int64
    ) {
        self.id = id
        self.issuer = issuer
        self.account = account
        self.secret = secret
        self.algorithm = algorithm
        self.digits = digits
        self.period = period
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var displayTitle: String {
        issuer.isEmpty ? account : issuer
    }

    public var displaySubtitle: String? {
        guard !issuer.isEmpty, !account.isEmpty else { return nil }
        return account
    }

    public var isWeakSecret: Bool {
        ((try? Base32.decode(secret).count) ?? 0) < TOTPUri.minimumStrongSecretBytes
    }

    /// Normalized `(issuer, account)` pair used for duplicate and conflict checks.
    public var normalizedLabel: (issuer: String, account: String) {
        (
            issuer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
    }

    public var description: String {
        "AuthenticatorEntry(id: \(id), issuer: \(issuer), account: \(account), secret: [redacted])"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: [
            "id": id,
            "issuer": issuer,
            "account": account,
            "algorithm": algorithm,
            "digits": digits,
            "period": period,
            "createdAt": createdAt,
            "updatedAt": updatedAt,
        ])
    }
}

/// Tombstone for a deleted authenticator entry: carries only its id and
/// deletion timestamp so the secret is scrubbed before local save or upload.
public struct AuthenticatorTombstone: Sendable, Equatable, Codable {
    public let id: String
    public var updatedAt: Int64

    public init(id: String, updatedAt: Int64) {
        self.id = id
        self.updatedAt = updatedAt
    }
}

/// Conflict state when adding a new `TOTPUri` against existing live entries.
public enum AuthenticatorConflict: Sendable, Equatable {
    case none
    /// Same normalized `(issuer, account)` AND same secret: refused with notice.
    case exactDuplicate(existing: AuthenticatorEntry)
    /// Same normalized `(issuer, account)` with a different secret: user must
    /// explicitly choose Keep both or Replace (never silent overwrite).
    case sameLabelDifferentSecret(existing: AuthenticatorEntry)
}

/// Explicit resolution when adding an entry that matches an existing label.
public enum AuthenticatorConflictResolution: Sendable, Equatable {
    /// Reject any exact duplicate or same-label conflict.
    case rejectOnConflict
    /// Keep the existing entry and add the new one with a distinct UUID.
    case keepBoth
    /// Replace the named existing entry's secret and parameters in place.
    case replace(id: String)
}

public enum AuthenticatorVaultError: Error, Equatable, CustomStringConvertible {
    case noStoreConfigured
    case exactDuplicate
    case labelConflict
    case entryNotFound
    case invalidSealedEnvelope
    case invalidVaultData

    public var description: String {
        switch self {
        case .noStoreConfigured:
            String(localized: "Authenticator storage isn't available for this account.", table: "Shared")
        case .exactDuplicate:
            String(localized: "This authenticator account is already saved in Peel.", table: "Shared")
        case .labelConflict:
            String(localized: "An authenticator account with that name already exists. Choose Keep both or Replace.", table: "Shared")
        case .entryNotFound:
            String(localized: "That authenticator account couldn't be found.", table: "Shared")
        case .invalidSealedEnvelope:
            String(localized: "The encrypted authenticator item couldn't be verified.", table: "Shared")
        case .invalidVaultData:
            String(localized: "The local authenticator vault couldn't be read.", table: "Shared")
        }
    }
}

/// Decrypted sync payload for one `peel.totp` preferences item (version 1).
public enum AuthenticatorSyncPayload: Sendable, Equatable {
    case live(AuthenticatorEntry)
    case deleted(id: String)

    public var id: String {
        switch self {
        case .live(let entry): entry.id
        case .deleted(let id): id
        }
    }
}

/// Domain-separated vault key derivation (HKDF-SHA256) and per-entry
/// AES-256-GCM sealing/opening matching the cross-platform Phase 1 contract.
public enum AuthenticatorCrypto {
    public static let preferenceKey = "peel.totp"
    public static let hkdfInfo = "peel authenticator vault v1"
    public static let envelopePrefix = "v1:"
    public static let aadPrefix = "peel.totp.v1:"

    /// Wire JSON structure matching Section 3.2 of the Peel Authenticator contract.
    private struct WirePayload: Codable {
        let v: Int
        let id: String
        let issuer: String?
        let account: String?
        let secret: String?
        let algorithm: String?
        let digits: Int?
        let period: Int?
        let createdAt: Int64?
        let deleted: Bool
    }

    /// Derives the 256-bit Authenticator vault key from `Engine.seed` (the
    /// 64-char lowercase hex string from `mnemonicToSeed`), with empty salt
    /// and info `"peel authenticator vault v1"`.
    public static func vaultKey(seed: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(seed.utf8)),
            salt: Data(),
            info: Data(hkdfInfo.utf8),
            outputByteCount: 32
        )
    }

    /// Additional authenticated data binding the ciphertext to its version and entry id.
    public static func aad(for entryID: String) -> Data {
        Data("\(aadPrefix)\(entryID)".utf8)
    }

    /// Encodes a live entry or tombstone into canonical sorted-key compact JSON.
    public static func encodePayload(_ payload: AuthenticatorSyncPayload) throws -> Data {
        let wire: WirePayload
        switch payload {
        case .live(let entry):
            wire = WirePayload(
                v: 1,
                id: entry.id,
                issuer: entry.issuer,
                account: entry.account,
                secret: entry.secret,
                algorithm: entry.algorithm.rawValue,
                digits: entry.digits,
                period: entry.period,
                createdAt: entry.createdAt,
                deleted: false
            )
        case .deleted(let id):
            wire = WirePayload(
                v: 1,
                id: id,
                issuer: nil,
                account: nil,
                secret: nil,
                algorithm: nil,
                digits: nil,
                period: nil,
                createdAt: nil,
                deleted: true
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(wire)
    }

    /// Seals `payload` with AES-256-GCM and formats `"v1:" + base64url_nopad(nonce || ct || tag)`.
    /// `nonce` is nil in production (fresh random 12-byte nonce per write) and
    /// injectable for cross-platform conformance vector testing.
    public static func seal(
        _ payload: AuthenticatorSyncPayload,
        using key: SymmetricKey,
        nonce: AES.GCM.Nonce? = nil
    ) throws -> String {
        let plaintext = try encodePayload(payload)
        return try sealRaw(plaintext, entryID: payload.id, using: key, nonce: nonce)
    }

    /// Seals raw UTF-8 JSON bytes for `entryID` under `key`.
    static func sealRaw(
        _ plaintext: Data,
        entryID: String,
        using key: SymmetricKey,
        nonce: AES.GCM.Nonce? = nil
    ) throws -> String {
        let sealedBox = try AES.GCM.seal(
            plaintext,
            using: key,
            nonce: nonce ?? AES.GCM.Nonce(),
            authenticating: aad(for: entryID)
        )
        guard let combined = sealedBox.combined else {
            throw AuthenticatorVaultError.invalidSealedEnvelope
        }
        return envelopePrefix + base64URLEncodeNoPad(combined)
    }

    /// Opens and verifies a `"v1:..."` sealed string for `entryID` at item timestamp `updatedAt`.
    public static func open(
        sealed: String,
        entryID: String,
        updatedAt: Int64,
        using key: SymmetricKey
    ) throws -> AuthenticatorSyncPayload {
        let plaintext = try openRaw(sealed: sealed, entryID: entryID, using: key)
        guard let wire = try? JSONDecoder().decode(WirePayload.self, from: plaintext),
              wire.v == 1,
              wire.id == entryID else {
            throw AuthenticatorVaultError.invalidSealedEnvelope
        }
        if wire.deleted {
            return .deleted(id: wire.id)
        }
        guard let rawSecret = wire.secret,
              let rawAlg = wire.algorithm,
              let algorithm = TOTPAlgorithm(caseInsensitive: rawAlg),
              let digits = wire.digits,
              let period = wire.period else {
            throw AuthenticatorVaultError.invalidSealedEnvelope
        }
        let validated = try TOTPUri(
            issuer: wire.issuer ?? "",
            account: wire.account ?? "",
            secret: rawSecret,
            algorithm: algorithm,
            digits: digits,
            period: period
        )
        let entry = AuthenticatorEntry(
            id: wire.id,
            issuer: validated.issuer,
            account: validated.account,
            secret: validated.secret,
            algorithm: validated.algorithm,
            digits: validated.digits,
            period: validated.period,
            createdAt: wire.createdAt ?? updatedAt,
            updatedAt: updatedAt
        )
        return .live(entry)
    }

    /// Opens and authenticates a `"v1:..."` envelope into its raw plaintext bytes.
    static func openRaw(sealed: String, entryID: String, using key: SymmetricKey) throws -> Data {
        guard sealed.hasPrefix(envelopePrefix) else {
            throw AuthenticatorVaultError.invalidSealedEnvelope
        }
        let encoded = String(sealed.dropFirst(envelopePrefix.count))
        guard let combined = base64URLDecodeNoPad(encoded), combined.count >= 28 else {
            throw AuthenticatorVaultError.invalidSealedEnvelope
        }
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key, authenticating: aad(for: entryID))
        } catch {
            throw AuthenticatorVaultError.invalidSealedEnvelope
        }
    }

    static func base64URLEncodeNoPad(_ data: Data) -> String {
        MediaToken.base64URLEncode(data).replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecodeNoPad(_ text: String) -> Data? {
        guard !text.isEmpty, text.count % 4 != 1 else { return nil }
        for byte in text.utf8 {
            let valid = (0x41...0x5A).contains(byte)      // A-Z
                || (0x61...0x7A).contains(byte)           // a-z
                || (0x30...0x39).contains(byte)           // 0-9
                || byte == 0x2D || byte == 0x5F           // '-' '_'
            if !valid { return nil }
        }
        return MediaToken.base64URLDecode(text)
    }
}

/// Persisted snapshot of the local hardware-backed authenticator vault
/// (`dev.peel.authenticator` Keychain item on Apple; never written to SQLite).
public struct AuthenticatorVaultData: Sendable, Equatable, Codable {
    public var version: Int
    public var entries: [AuthenticatorEntry]
    public var tombstones: [AuthenticatorTombstone]

    public init(version: Int = 1, entries: [AuthenticatorEntry] = [], tombstones: [AuthenticatorTombstone] = []) {
        self.version = version
        self.entries = entries
        self.tombstones = tombstones
    }

    /// Live entries in stable user-facing order (issuer/title, then account, then createdAt).
    public var sortedEntries: [AuthenticatorEntry] {
        entries.sorted { lhs, rhs in
            let lt = lhs.displayTitle.lowercased()
            let rt = rhs.displayTitle.lowercased()
            if lt != rt { return lt < rt }
            let la = lhs.account.lowercased()
            let ra = rhs.account.lowercased()
            if la != ra { return la < ra }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    /// Checks whether adding `uri` conflicts with any existing live entry.
    public func conflict(for uri: TOTPUri) -> AuthenticatorConflict {
        let targetIssuer = uri.issuer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetAccount = uri.account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchingLabel = entries.filter { entry in
            let label = entry.normalizedLabel
            return label.issuer == targetIssuer && label.account == targetAccount
        }
        if let exact = matchingLabel.first(where: { $0.secret == uri.secret }) {
            return .exactDuplicate(existing: exact)
        }
        if let sameLabel = matchingLabel.first {
            return .sameLabelDifferentSecret(existing: sameLabel)
        }
        return .none
    }

    /// Adds or replaces an entry according to `resolution`.
    @discardableResult
    public mutating func add(
        _ uri: TOTPUri,
        resolution: AuthenticatorConflictResolution = .rejectOnConflict,
        id: String = UUID().uuidString.lowercased(),
        at now: Date = .now
    ) throws -> AuthenticatorEntry {
        let nowSeconds = Int64(floor(now.timeIntervalSince1970))
        switch conflict(for: uri) {
        case .exactDuplicate:
            throw AuthenticatorVaultError.exactDuplicate
        case .sameLabelDifferentSecret:
            switch resolution {
            case .rejectOnConflict:
                throw AuthenticatorVaultError.labelConflict
            case .keepBoth:
                break
            case .replace(let existingID):
                return try replace(id: existingID, with: uri, at: nowSeconds)
            }
        case .none:
            if case .replace(let existingID) = resolution {
                return try replace(id: existingID, with: uri, at: nowSeconds)
            }
        }

        let entry = AuthenticatorEntry(
            id: id.lowercased(),
            issuer: uri.issuer,
            account: uri.account,
            secret: uri.secret,
            algorithm: uri.algorithm,
            digits: uri.digits,
            period: uri.period,
            createdAt: nowSeconds,
            updatedAt: nowSeconds
        )
        entries.append(entry)
        tombstones.removeAll { $0.id == entry.id }
        return entry
    }

    private mutating func replace(id existingID: String, with uri: TOTPUri, at nowSeconds: Int64) throws -> AuthenticatorEntry {
        guard let index = entries.firstIndex(where: { $0.id == existingID }) else {
            throw AuthenticatorVaultError.entryNotFound
        }
        let previous = entries[index]
        let bumped = max(nowSeconds, previous.updatedAt + 1)
        let updated = AuthenticatorEntry(
            id: previous.id,
            issuer: uri.issuer,
            account: uri.account,
            secret: uri.secret,
            algorithm: uri.algorithm,
            digits: uri.digits,
            period: uri.period,
            createdAt: previous.createdAt,
            updatedAt: bumped
        )
        entries[index] = updated
        tombstones.removeAll { $0.id == updated.id }
        return updated
    }

    /// Deletes a live entry and records a secret-free tombstone with a
    /// monotonically bumped timestamp so deletion syncs across devices.
    public mutating func delete(id: String, at now: Date = .now) throws {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            throw AuthenticatorVaultError.entryNotFound
        }
        let existing = entries.remove(at: index)
        let nowSeconds = Int64(floor(now.timeIntervalSince1970))
        let previousTombstone = tombstones.first(where: { $0.id == id })?.updatedAt ?? 0
        let bumped = max(nowSeconds, max(existing.updatedAt, previousTombstone) + 1)
        tombstones.removeAll { $0.id == id }
        tombstones.append(AuthenticatorTombstone(id: id, updatedAt: bumped))
    }

    /// Reads the vault from a `SecretItem` (`Profile.authenticator`).
    public static func load(from store: any SecretItem) throws -> AuthenticatorVaultData {
        guard let data = try store.read() else { return AuthenticatorVaultData() }
        do {
            let decoded = try JSONDecoder().decode(AuthenticatorVaultData.self, from: data)
            guard decoded.version == 1 else { throw AuthenticatorVaultError.invalidVaultData }
            return decoded
        } catch let error as AuthenticatorVaultError {
            throw error
        } catch {
            throw AuthenticatorVaultError.invalidVaultData
        }
    }

    /// Writes the vault to a `SecretItem` (`Profile.authenticator`).
    public func save(to store: any SecretItem) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try store.write(try encoder.encode(self))
    }

    /// Timestamp of the local record (live or tombstone) for `id`, if any.
    func updatedAt(for id: String) -> Int64? {
        if let live = entries.first(where: { $0.id == id }) { return live.updatedAt }
        if let tomb = tombstones.first(where: { $0.id == id }) { return tomb.updatedAt }
        return nil
    }

    /// Sealed sync payload for `id` (live or tombstone), if locally known.
    func syncPayload(for id: String) -> (payload: AuthenticatorSyncPayload, updatedAt: Int64)? {
        if let live = entries.first(where: { $0.id == id }) {
            return (.live(live), live.updatedAt)
        }
        if let tomb = tombstones.first(where: { $0.id == id }) {
            return (.deleted(id: tomb.id), tomb.updatedAt)
        }
        return nil
    }

    /// All locally known ids (live entries and tombstones), in deterministic order.
    var allRecordIDs: [String] {
        var seen = Set<String>()
        var ids: [String] = []
        for id in entries.map(\.id) + tombstones.map(\.id) {
            if seen.insert(id).inserted { ids.append(id) }
        }
        return ids.sorted()
    }

    /// Applies a remote `AuthenticatorSyncPayload` at `remoteDate`, returning
    /// true when the local vault state actually changed.
    @discardableResult
    mutating func applyRemote(_ payload: AuthenticatorSyncPayload, updatedAt remoteDate: Int64) -> Bool {
        switch payload {
        case .live(let remote):
            if let existing = entries.first(where: { $0.id == remote.id }), existing == remote {
                return false
            }
            entries.removeAll { $0.id == remote.id }
            tombstones.removeAll { $0.id == remote.id }
            entries.append(remote)
            return true
        case .deleted(let id):
            let hadLive = entries.contains { $0.id == id }
            let existingTomb = tombstones.first { $0.id == id }
            if !hadLive, existingTomb?.updatedAt == remoteDate {
                return false
            }
            entries.removeAll { $0.id == id }
            tombstones.removeAll { $0.id == id }
            tombstones.append(AuthenticatorTombstone(id: id, updatedAt: remoteDate))
            return true
        }
    }

    /// Outcome of merging the local vault against `PreferencesFile`'s `peel.totp` items.
    struct SyncMerge {
        var vault: AuthenticatorVaultData
        var vaultChanged: Bool
        var applied: [PreferenceID]
        var uploaded: [PreferenceID]
    }

    /// Merges `self` with all `peel.totp` items in `file` under `key`:
    /// - Per `entry_id`, strictly newer `updatedAt` wins (ties keep remote).
    /// - Unreadable or unauthenticated remote items are skipped without
    ///   aborting sync of other entries or other preferences.
    /// - Local records absent from `file` with a positive timestamp are sealed
    ///   and appended.
    func merged(
        into file: inout PreferencesFile,
        using key: SymmetricKey
    ) -> SyncMerge {
        var next = self
        var vaultChanged = false
        var applied: [PreferenceID] = []
        var uploaded: [PreferenceID] = []

        var remoteIndexes: [String: [Int]] = [:]
        for (index, item) in file.items.enumerated() {
            guard item["key"]?.string == AuthenticatorCrypto.preferenceKey,
                  let id = item["identifier"]?.string, !id.isEmpty else { continue }
            remoteIndexes[id, default: []].append(index)
        }

        // 1. Walk all remote peel.totp items in file order.
        let orderedRemoteIDs = remoteIndexes.keys.sorted {
            (remoteIndexes[$0]?.first ?? 0) < (remoteIndexes[$1]?.first ?? 0)
        }
        var handled = Set<String>()
        for id in orderedRemoteIDs {
            handled.insert(id)
            guard let indexes = remoteIndexes[id], let last = indexes.last else { continue }
            let item = file.items[last]
            // A date no Int64 holds ("1e30") is a corrupt item, skipped like one: converting it would trap.
            guard let remoteDate = Int64(exactly: PreferencesFile.date(of: item).rounded(.down)),
                  let sealed = item["value"]?.string else { continue }

            let decodedRemote: AuthenticatorSyncPayload
            do {
                decodedRemote = try AuthenticatorCrypto.open(
                    sealed: sealed,
                    entryID: id,
                    updatedAt: remoteDate,
                    using: key
                )
            } catch {
                // Skip unreadable/unauthenticated item without aborting sync.
                continue
            }

            let pair = PreferenceID(key: AuthenticatorCrypto.preferenceKey, identifier: id)
            if let local = next.syncPayload(for: id), local.updatedAt > remoteDate {
                // Strictly newer locally -> seal and replace all copies in the file.
                if let resealed = try? AuthenticatorCrypto.seal(local.payload, using: key) {
                    let replacement: [String: JSONValue] = [
                        "key": .string(AuthenticatorCrypto.preferenceKey),
                        "identifier": .string(id),
                        "date": .string(String(local.updatedAt)),
                        "value": .string(resealed),
                    ]
                    for index in indexes { file.items[index] = replacement }
                    uploaded.append(pair)
                }
            } else {
                // Remote is newer or tied -> remote wins.
                if next.applyRemote(decodedRemote, updatedAt: remoteDate) {
                    vaultChanged = true
                    applied.append(pair)
                }
            }
        }

        // 2. Upload local records absent from the remote file.
        for id in next.allRecordIDs where !handled.contains(id) {
            guard let local = next.syncPayload(for: id), local.updatedAt > 0 else { continue }
            guard let sealed = try? AuthenticatorCrypto.seal(local.payload, using: key) else { continue }
            file.items.append([
                "key": .string(AuthenticatorCrypto.preferenceKey),
                "identifier": .string(id),
                "date": .string(String(local.updatedAt)),
                "value": .string(sealed),
            ])
            uploaded.append(PreferenceID(key: AuthenticatorCrypto.preferenceKey, identifier: id))
        }

        return SyncMerge(vault: next, vaultChanged: vaultChanged, applied: applied, uploaded: uploaded)
    }
}
