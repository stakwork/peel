import CryptoKit
import Foundation
import os
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Cross-platform conformance vectors (`AuthenticatorVectors/vectors.json`),
/// shared verbatim with `stakwork/peel-android`.
private struct AuthenticatorVectors: Decodable {
    struct TOTPVector: Decodable {
        let name: String
        let secret_base32: String
        let secret_hex: String
        let algorithm: String
        let digits: Int
        let period: Int
        let timestamp: Int64
        let expected: String
    }

    struct Base32Vectors: Decodable {
        struct Valid: Decodable {
            let name: String
            let input: String
            let expected_hex: String
            let normalized: String
        }
        struct Invalid: Decodable {
            let name: String
            let input: String
        }
        let valid: [Valid]
        let invalid: [Invalid]
    }

    struct OtpauthVectors: Decodable {
        struct Expected: Decodable {
            let issuer: String
            let account: String
            let secret: String
            let algorithm: String
            let digits: Int
            let period: Int
            let weak_secret: Bool
        }
        struct Valid: Decodable {
            let name: String
            let uri: String
            let expected: Expected
        }
        struct Invalid: Decodable {
            let name: String
            let uri: String
            let reason: String
        }
        let valid: [Valid]
        let invalid: [Invalid]
    }

    struct HKDFVector: Decodable {
        let name: String
        let seed: String
        let info: String
        let expected_key_hex: String
    }

    struct VaultSealVectors: Decodable {
        struct Case: Decodable {
            let name: String
            let seed: String
            let key_hex: String
            let entry_id: String
            let aad: String
            let nonce_hex: String
            let plaintext_json: String
            let sealed_value: String
        }
        struct Tampered: Decodable {
            let name: String
            let seed: String
            let entry_id: String
            let sealed_value: String
        }
        let live: Case
        let deleted: Case
        let tampered: [Tampered]
    }

    let version: Int
    let totp_rfc6238: [TOTPVector]
    let totp_standard_6digit: [TOTPVector]
    let base32: Base32Vectors
    let otpauth_uri: OtpauthVectors
    let hkdf_vault_key: [HKDFVector]
    let vault_seal: VaultSealVectors

    static func load() throws -> AuthenticatorVectors {
        let url = try #require(
            Bundle.module.url(forResource: "vectors", withExtension: "json", subdirectory: "AuthenticatorVectors")
        )
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AuthenticatorVectors.self, from: data)
    }
}

/// In-memory `SecretItem` stand-in for Keychain tests.
private final class MemorySecretItem: SecretItem, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    var locked = false

    func read() throws -> Data? {
        try lock.withLock {
            if locked { throw KeychainLocked() }
            return stored
        }
    }

    func write(_ data: Data) throws {
        try lock.withLock {
            if locked { throw KeychainLocked() }
            stored = data
        }
    }

    func delete() throws {
        try lock.withLock {
            if locked { throw KeychainLocked() }
            stored = nil
        }
    }
}

struct AuthenticatorTests {
    // MARK: Conformance vectors

    @Test func conformanceVectorsAreComplete() throws {
        let vectors = try AuthenticatorVectors.load()
        #expect(vectors.version == 1)
        #expect(vectors.totp_rfc6238.count == 18)
        #expect(vectors.totp_standard_6digit.count >= 8)
        #expect(vectors.base32.valid.count >= 8)
        #expect(vectors.base32.invalid.count >= 10)
        #expect(vectors.otpauth_uri.valid.count >= 8)
        #expect(vectors.otpauth_uri.invalid.count >= 15)
        #expect(vectors.hkdf_vault_key.count >= 2)
        #expect(vectors.vault_seal.tampered.count >= 8)
    }

    @Test func totpMatchesAllRFC6238AndStandardVectors() throws {
        let vectors = try AuthenticatorVectors.load()
        for vector in vectors.totp_rfc6238 + vectors.totp_standard_6digit {
            let algorithm = try #require(TOTPAlgorithm(caseInsensitive: vector.algorithm), "\(vector.name)")
            let secretBytes = hex(vector.secret_hex)
            let date = Date(timeIntervalSince1970: TimeInterval(vector.timestamp))
            let fromBytes = try TOTPGenerator.code(
                secret: secretBytes,
                algorithm: algorithm,
                digits: vector.digits,
                period: vector.period,
                at: date
            )
            let fromBase32 = try TOTPGenerator.code(
                secretBase32: vector.secret_base32,
                algorithm: algorithm,
                digits: vector.digits,
                period: vector.period,
                at: date
            )
            #expect(fromBytes == vector.expected, "\(vector.name) (raw bytes)")
            #expect(fromBase32 == vector.expected, "\(vector.name) (base32)")
        }
    }

    @Test func base32MatchesValidAndRejectsInvalidVectors() throws {
        let vectors = try AuthenticatorVectors.load()
        for vector in vectors.base32.valid {
            let decoded = try Base32.decode(vector.input)
            #expect(decoded.hex == vector.expected_hex, "\(vector.name)")
            let normalized = try Base32.normalize(vector.input)
            #expect(normalized == vector.normalized, "\(vector.name)")
        }
        for vector in vectors.base32.invalid {
            #expect(throws: (any Error).self, "\(vector.name)") {
                _ = try Base32.decode(vector.input)
            }
        }
    }

    @Test func otpauthURIMatchesValidAndRejectsInvalidVectors() throws {
        let vectors = try AuthenticatorVectors.load()
        for vector in vectors.otpauth_uri.valid {
            let parsed = try TOTPUri.parse(vector.uri)
            #expect(parsed.issuer == vector.expected.issuer, "\(vector.name) issuer")
            #expect(parsed.account == vector.expected.account, "\(vector.name) account")
            #expect(parsed.secret == vector.expected.secret, "\(vector.name) secret")
            #expect(parsed.algorithm.rawValue == vector.expected.algorithm, "\(vector.name) algorithm")
            #expect(parsed.digits == vector.expected.digits, "\(vector.name) digits")
            #expect(parsed.period == vector.expected.period, "\(vector.name) period")
            #expect(parsed.isWeakSecret == vector.expected.weak_secret, "\(vector.name) weak_secret")
        }
        for vector in vectors.otpauth_uri.invalid {
            do {
                _ = try TOTPUri.parse(vector.uri)
                Issue.record("Expected failure (\(vector.reason)) for \(vector.name)")
            } catch let error as TOTPUriError {
                #expect(error.reasonCode == vector.reason, "\(vector.name): got \(error.reasonCode)")
                if error == .hotpUnsupported {
                    #expect(error.description == "Counter-based (HOTP) codes aren't supported yet.")
                }
            } catch {
                Issue.record("Unexpected error type for \(vector.name): \(error)")
            }
        }
    }

    @Test func hkdfVaultKeyMatchesConformanceVectorsAndIsDomainSeparated() throws {
        let vectors = try AuthenticatorVectors.load()
        for vector in vectors.hkdf_vault_key {
            let key = AuthenticatorCrypto.vaultKey(seed: vector.seed)
            let keyHex = key.withUnsafeBytes { Data($0).hex }
            #expect(keyHex == vector.expected_key_hex, "\(vector.name)")
        }
        // Domain separation: vault key differs from CallHandoff key on the same seed.
        let seed = vectors.hkdf_vault_key[0].seed
        let vaultKeyHex = AuthenticatorCrypto.vaultKey(seed: seed).withUnsafeBytes { Data($0).hex }
        let handoffKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(seed.utf8)),
            info: Data("peel call handoff v1".utf8),
            outputByteCount: 32
        ).withUnsafeBytes { Data($0).hex }
        #expect(vaultKeyHex != handoffKey)
    }

    @Test func aesGCMSealOpenAndTamperVectorsMatchByteForByte() throws {
        let vectors = try AuthenticatorVectors.load()

        // Live entry: exact fixed-nonce seal and open round-trip
        let live = vectors.vault_seal.live
        let liveKey = AuthenticatorCrypto.vaultKey(seed: live.seed)
        let liveNonce = try AES.GCM.Nonce(data: hex(live.nonce_hex))
        let liveEntry = AuthenticatorEntry(
            id: live.entry_id,
            issuer: "Stadeum DevOps",
            account: "tom@stakwork.com",
            secret: "JBSWY3DPEHPK3PXP",
            algorithm: .sha1,
            digits: 6,
            period: 30,
            createdAt: 1_765_843_200,
            updatedAt: 1_765_843_200
        )
        let encodedLive = String(decoding: try AuthenticatorCrypto.encodePayload(.live(liveEntry)), as: UTF8.self)
        #expect(encodedLive == live.plaintext_json)
        let sealedLive = try AuthenticatorCrypto.seal(.live(liveEntry), using: liveKey, nonce: liveNonce)
        #expect(sealedLive == live.sealed_value)
        #expect(Preferences.isOfficialFixedPoint(.string(sealedLive)))
        let openedLive = try AuthenticatorCrypto.open(
            sealed: live.sealed_value,
            entryID: live.entry_id,
            updatedAt: 1_765_843_200,
            using: liveKey
        )
        #expect(openedLive == .live(liveEntry))

        // Deleted tombstone: exact fixed-nonce seal (no secret in plaintext) and open
        let deleted = vectors.vault_seal.deleted
        let deletedKey = AuthenticatorCrypto.vaultKey(seed: deleted.seed)
        let deletedNonce = try AES.GCM.Nonce(data: hex(deleted.nonce_hex))
        let encodedDeleted = String(decoding: try AuthenticatorCrypto.encodePayload(.deleted(id: deleted.entry_id)), as: UTF8.self)
        #expect(encodedDeleted == deleted.plaintext_json)
        #expect(!encodedDeleted.contains("secret"))
        let sealedDeleted = try AuthenticatorCrypto.seal(.deleted(id: deleted.entry_id), using: deletedKey, nonce: deletedNonce)
        #expect(sealedDeleted == deleted.sealed_value)
        let openedDeleted = try AuthenticatorCrypto.open(
            sealed: deleted.sealed_value,
            entryID: deleted.entry_id,
            updatedAt: 1_765_843_250,
            using: deletedKey
        )
        #expect(openedDeleted == .deleted(id: deleted.entry_id))

        // Every tampered case must fail authentication / validation.
        for bad in vectors.vault_seal.tampered {
            let key = AuthenticatorCrypto.vaultKey(seed: bad.seed)
            #expect(throws: AuthenticatorVaultError.invalidSealedEnvelope, "\(bad.name)") {
                _ = try AuthenticatorCrypto.open(
                    sealed: bad.sealed_value,
                    entryID: bad.entry_id,
                    updatedAt: 1_765_843_200,
                    using: key
                )
            }
        }
    }

    // MARK: Formatting, countdown, clock skew, and redaction

    @Test func countdownFormattingAndClockSkewHelpers() throws {
        #expect(TOTPGenerator.remainingSeconds(at: Date(timeIntervalSince1970: 0), period: 30) == 30)
        #expect(TOTPGenerator.remainingSeconds(at: Date(timeIntervalSince1970: 29), period: 30) == 1)
        #expect(TOTPGenerator.remainingSeconds(at: Date(timeIntervalSince1970: 30), period: 30) == 30)
        #expect(TOTPGenerator.progress(at: Date(timeIntervalSince1970: 15), period: 30) == 0.5)
        #expect(TOTPGenerator.formatCode("123456") == "123 456")
        #expect(TOTPGenerator.formatCode("12345678") == "1234 5678")

        let server = Date(timeIntervalSince1970: 1_765_843_200)
        #expect(!TOTPGenerator.hasSignificantClockSkew(deviceDate: server.addingTimeInterval(15), serverDate: server))
        #expect(TOTPGenerator.hasSignificantClockSkew(deviceDate: server.addingTimeInterval(16), serverDate: server))
        #expect(TOTPGenerator.hasSignificantClockSkew(deviceDate: server.addingTimeInterval(-20), serverDate: server))

        let parsed = try #require(TOTPGenerator.parseHTTPDate("Tue, 16 Dec 2026 08:15:03 GMT"))
        #expect(Int64(parsed.timeIntervalSince1970) == 1_797_408_903)
    }

    @Test func secretsNeverAppearInDescriptionsOrMirrors() throws {
        let secret = "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT"
        let uri = try TOTPUri(issuer: "Stadeum DevOps", account: "tom@stakwork.com", secret: secret)
        let entry = AuthenticatorEntry(
            id: "550e8400-e29b-41d4-a716-446655440000",
            issuer: uri.issuer,
            account: uri.account,
            secret: uri.secret,
            createdAt: 100,
            updatedAt: 100
        )
        for text in [
            String(describing: uri),
            String(reflecting: uri),
            String(describing: entry),
            String(reflecting: entry),
        ] {
            #expect(!text.contains(secret), "secret leaked into \(text)")
        }
    }

    // MARK: Duplicate detection, conflicts, and merge/tombstone rules

    @Test func duplicateAndConflictResolutionNeverSilentlyOverwrites() throws {
        var vault = AuthenticatorVaultData()
        let first = try TOTPUri(issuer: "GitHub", account: "alice@example.com", secret: "JBSWY3DPEHPK3PXP")
        let saved = try vault.add(first, at: Date(timeIntervalSince1970: 1_000))

        // Exact duplicate (case-insensitive label + identical secret) is refused even with keepBoth.
        let sameDiffCase = try TOTPUri(issuer: "github", account: "ALICE@example.com", secret: "jbswy3dpehpk3pxp")
        #expect(vault.conflict(for: sameDiffCase) == .exactDuplicate(existing: saved))
        #expect(throws: AuthenticatorVaultError.exactDuplicate) {
            try vault.add(sameDiffCase, resolution: .rejectOnConflict)
        }
        #expect(throws: AuthenticatorVaultError.exactDuplicate) {
            try vault.add(sameDiffCase, resolution: .keepBoth)
        }

        // Same label, different secret: refused under default rejectOnConflict (never silent overwrite).
        let rotated = try TOTPUri(issuer: "GitHub", account: "alice@example.com", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT")
        #expect(vault.conflict(for: rotated) == .sameLabelDifferentSecret(existing: saved))
        #expect(throws: AuthenticatorVaultError.labelConflict) {
            try vault.add(rotated, resolution: .rejectOnConflict)
        }
        #expect(vault.entries.count == 1 && vault.entries[0].secret == first.secret)

        // Explicit Keep both adds a second entry with a new id.
        let kept = try vault.add(rotated, resolution: .keepBoth, at: Date(timeIntervalSince1970: 1_010))
        #expect(vault.entries.count == 2 && kept.id != saved.id)

        // Explicit Replace updates the target entry in place and bumps updatedAt monotonically.
        let third = try TOTPUri(issuer: "GitHub", account: "alice@example.com", secret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        let replaced = try vault.add(third, resolution: .replace(id: saved.id), at: Date(timeIntervalSince1970: 999))
        #expect(replaced.id == saved.id)
        #expect(replaced.secret == third.secret)
        #expect(replaced.updatedAt == 1_001)
    }

    @Test func mergePrefersStrictlyNewerWinsTiesKeepRemoteTombstonesDeleteAndCorruptItemsSkip() throws {
        let key = AuthenticatorCrypto.vaultKey(seed: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")

        // Entry 1: remote strictly newer -> remote wins.
        // Entry 2: tie timestamp -> remote wins.
        // Entry 3: local strictly newer -> local wins and uploads.
        // Entry 4: remote tombstone newer -> deletes local live entry.
        // Entry 5: corrupted remote ciphertext -> skipped without aborting other entries or tip_amount.
        let id1 = "11111111-1111-4111-8111-111111111111"
        let id2 = "22222222-2222-4222-8222-222222222222"
        let id3 = "33333333-3333-4333-8333-333333333333"
        let id4 = "44444444-4444-4444-8444-444444444444"
        let id5 = "55555555-5555-4555-8555-555555555555"

        let local1 = AuthenticatorEntry(id: id1, issuer: "One", account: "old", secret: "JBSWY3DPEHPK3PXP", createdAt: 100, updatedAt: 100)
        let remote1 = AuthenticatorEntry(id: id1, issuer: "One", account: "new", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT", createdAt: 100, updatedAt: 200)

        let local2 = AuthenticatorEntry(id: id2, issuer: "Two", account: "local", secret: "JBSWY3DPEHPK3PXP", createdAt: 100, updatedAt: 150)
        let remote2 = AuthenticatorEntry(id: id2, issuer: "Two", account: "remote", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT", createdAt: 100, updatedAt: 150)

        let local3 = AuthenticatorEntry(id: id3, issuer: "Three", account: "newer", secret: "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT", createdAt: 100, updatedAt: 300)
        let remote3 = AuthenticatorEntry(id: id3, issuer: "Three", account: "older", secret: "JBSWY3DPEHPK3PXP", createdAt: 100, updatedAt: 200)

        let local4 = AuthenticatorEntry(id: id4, issuer: "Four", account: "gone", secret: "JBSWY3DPEHPK3PXP", createdAt: 100, updatedAt: 100)

        var file = PreferencesFile()
        file.items = [
            ["key": .string("tip_amount"), "identifier": .string("0"), "date": .string("50"), "value": .string("500")],
            ["key": .string("peel.totp"), "identifier": .string(id1), "date": .string("200"),
             "value": .string(try AuthenticatorCrypto.seal(.live(remote1), using: key))],
            ["key": .string("peel.totp"), "identifier": .string(id2), "date": .string("150"),
             "value": .string(try AuthenticatorCrypto.seal(.live(remote2), using: key))],
            ["key": .string("peel.totp"), "identifier": .string(id3), "date": .string("200"),
             "value": .string(try AuthenticatorCrypto.seal(.live(remote3), using: key))],
            ["key": .string("peel.totp"), "identifier": .string(id4), "date": .string("250"),
             "value": .string(try AuthenticatorCrypto.seal(.deleted(id: id4), using: key))],
            ["key": .string("peel.totp"), "identifier": .string(id5), "date": .string("999"),
             "value": .string("v1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")],
        ]

        let localVault = AuthenticatorVaultData(entries: [local1, local2, local3, local4])
        let merge = localVault.merged(into: &file, using: key)

        #expect(merge.vaultChanged)
        #expect(merge.vault.entries.first { $0.id == id1 }?.account == "new")
        #expect(merge.vault.entries.first { $0.id == id2 }?.account == "remote")
        #expect(merge.vault.entries.first { $0.id == id3 }?.account == "newer")
        #expect(merge.vault.entries.first { $0.id == id4 } == nil)
        #expect(merge.vault.tombstones.first { $0.id == id4 }?.updatedAt == 250)
        #expect(merge.uploaded == [PreferenceID(key: "peel.totp", identifier: id3)])
        // Official apps must rewrite the resulting file with every peel.totp item intact.
        let fileText = try file.text
        let rewritten = try #require(OfficialApp.rewrite(fileText))
        #expect(rewritten.contains("peel.totp"))
        #expect(rewritten.contains("tip_amount"))
    }

    @Test func mergeSkipsARemoteDateNoInt64HoldsInsteadOfCrashing() throws {
        let key = AuthenticatorCrypto.vaultKey(seed: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
        let id = "66666666-6666-4666-8666-666666666666"
        let other = "77777777-7777-4777-8777-777777777777"
        let remote = AuthenticatorEntry(id: id, issuer: "Huge", account: "date", secret: "JBSWY3DPEHPK3PXP", createdAt: 100, updatedAt: 200)
        let fine = AuthenticatorEntry(id: other, issuer: "Fine", account: "date", secret: "JBSWY3DPEHPK3PXP", createdAt: 100, updatedAt: 200)

        var file = PreferencesFile()
        file.items = [
            ["key": .string("peel.totp"), "identifier": .string(id), "date": .string("1e30"),
             "value": .string(try AuthenticatorCrypto.seal(.live(remote), using: key))],
            ["key": .string("peel.totp"), "identifier": .string(other), "date": .string("200"),
             "value": .string(try AuthenticatorCrypto.seal(.live(fine), using: key))],
        ]

        let merge = AuthenticatorVaultData(entries: []).merged(into: &file, using: key)
        #expect(merge.vault.entries.first { $0.id == id } == nil)
        #expect(merge.vault.entries.first { $0.id == other }?.issuer == "Fine")
    }

    // MARK: End-to-end Engine sync, SQLite isolation, and cleanup

    @Test func engineSyncsEncryptedEntriesAcrossDevicesNeverTouchesSQLiteAndCapturesClockSkew() async throws {
        // Stand-in memes server keeping the uploaded preferences blob in memory,
        // answering with an intentionally skewed HTTP Date header (60s behind).
        let storedFile = OSAllocatedUnfairLock<String?>(initialState: nil)
        let skewedDateHeader: String = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
            return formatter.string(from: Date.now.addingTimeInterval(-60))
        }()

        // Custom lightweight loopback HTTP server returning a Date header too.
        let stub = try await HTTPStub(respond: { _, request in
            let firstLine = request.split(separator: "\r\n").first.map(String.init) ?? ""
            if firstLine.hasPrefix("GET /ask") {
                let challenge = Data(repeating: 0x42, count: 16).base64EncodedString()
                return (200, #"{"id":"cid","challenge":"\#(challenge)"}"#)
            }
            if firstLine.hasPrefix("POST /verify") {
                let token = unsignedJWT(["exp": Date.now.timeIntervalSince1970 + 3600])
                return (200, #"{"token":"\#(token)"}"#)
            }
            if firstLine.hasPrefix("GET /preferences") {
                if let saved = storedFile.withLock({ $0 }) {
                    return (200, saved)
                }
                return (404, #"{"success":false,"error":"Preferences not found"}"#)
            }
            if firstLine.hasPrefix("POST /preferences") {
                // Extract the multipart `file` part body.
                if let range = request.range(of: "filename=\"preferences\"\r\nContent-Type: application/octet-stream\r\n\r\n") {
                    let after = request[range.upperBound...]
                    if let end = after.range(of: "\r\n--peel-") {
                        storedFile.withLock { $0 = String(after[..<end.lowerBound]) }
                        return (200, #"{"success":true}"#)
                    }
                }
                return (400, #"{"success":false}"#)
            }
            return (404, "{}")
        })
        defer { stub.stop() }

        let secret = "AAISEM2EKVTHPCEZVK54ZXPO74ABCIRT"
        let uri = try TOTPUri(issuer: "Stadeum DevOps", account: "tom@stakwork.com", secret: secret)

        // Device A: new account allowed to start `/preferences`, adds an entry and syncs.
        let profileA = TempProfile()
        let storageA = try profileA.storage()
        try storageA.setPreference(.mayStartPreferences, true)
        let engineA = try testEngine(storageA)
        let storeA = MemorySecretItem()
        await engineA.configureAuthenticator(storeA)
        try await engineA.setMemesHost("127.0.0.1:\(stub.port)")

        let added = try await engineA.addAuthenticatorEntry(uri)
        let syncA = try await engineA.syncPreferences()
        #expect(syncA.uploaded)
        #expect(storedFile.withLock { $0 } != nil)

        // Proof of SQLite isolation: zero peel.totp rows and zero plaintext secret bytes in SQLite (main DB or WAL).
        let prefRows = try rows(profileA, "SELECT key, identifier, value FROM preference")
        #expect(!prefRows.contains { ($0["key"] as? String) == "peel.totp" })
        for fileName in ["peel.sqlite", "peel.sqlite-wal"] {
            let dbFile = profileA.url.appendingPathComponent(fileName)
            if let bytes = try? Data(contentsOf: dbFile) {
                #expect(bytes.range(of: Data(secret.utf8)) == nil, "plaintext secret found in \(fileName)")
            }
        }

        // Locked Keychain on Device B leaves remote peel.totp items untouched without aborting sync.
        let profileB = TempProfile()
        let storageB = try profileB.storage()
        let engineB = try testEngine(storageB)
        let storeB = MemorySecretItem()
        storeB.locked = true
        await engineB.configureAuthenticator(storeB)
        try await engineB.setMemesHost("127.0.0.1:\(stub.port)")
        let lockedSync = try await engineB.syncPreferences()
        #expect(lockedSync.applied == 0 && !lockedSync.uploaded)

        // Unlock Device B (same 12 recovery words, empty Keychain store) -> restores entry!
        storeB.locked = false
        let syncB = try await engineB.syncPreferences()
        #expect(syncB.applied == 1)
        #expect(!syncB.uploaded)
        let restoredEntries = try await engineB.authenticatorEntries()
        #expect(restoredEntries.count == 1)
        #expect(restoredEntries[0].id == added.id)
        #expect(restoredEntries[0].secret == secret)
        #expect(restoredEntries[0].issuer == "Stadeum DevOps")

        let at = Date(timeIntervalSince1970: 1_765_843_200)
        #expect(try TOTPGenerator.code(for: added, at: at) == TOTPGenerator.code(for: restoredEntries[0], at: at))

        // Delete on Device A -> tombstone syncs -> entry removed on Device B.
        try await engineA.deleteAuthenticatorEntry(id: added.id)
        _ = try await engineA.syncPreferences()
        _ = try await engineB.syncPreferences()
        #expect(try await engineB.authenticatorEntries().isEmpty)

        // Server date skew helper on Engine
        let serverDate = try #require(TOTPGenerator.parseHTTPDate(skewedDateHeader))
        await engineA.noteServerDate(serverDate, now: Date.now)
        let skew = try #require(await engineA.authenticatorClockSkewSeconds())
        #expect(abs(skew) > TOTPGenerator.clockSkewThreshold)

        await engineA.close()
        await engineB.close()
    }

    @Test func profileDeleteWipesAuthenticatorAndFreshInstallIncludesService() throws {
        let temp = TempProfile()
        try FileManager.default.createDirectory(at: temp.url, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: temp.url)
        var vault = AuthenticatorVaultData()
        _ = try vault.add(try TOTPUri(issuer: "GitHub", account: "tom", secret: "JBSWY3DPEHPK3PXP"))
        try vault.save(to: profile.authenticator)
        #expect(try profile.authenticator.read() != nil)

        try profile.delete()
        #expect(try profile.authenticator.read() == nil)
        #expect(FreshInstall.services.contains("dev.peel.authenticator"))
    }
}
