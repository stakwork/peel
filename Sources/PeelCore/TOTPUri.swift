import Foundation

/// Hash algorithm for RFC 6238 TOTP generation.
public enum TOTPAlgorithm: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case sha1 = "SHA1"
    case sha256 = "SHA256"
    case sha512 = "SHA512"

    public init?(caseInsensitive raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "SHA1", "SHA-1": self = .sha1
        case "SHA256", "SHA-256": self = .sha256
        case "SHA512", "SHA-512": self = .sha512
        default: return nil
        }
    }
}

/// RFC 4648 Base32 decoder and canonicalizer for TOTP shared secrets.
public enum Base32 {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case empty
        case invalidCharacter
        case invalidLength
        case invalidPadding

        public var description: String {
            switch self {
            case .empty: "the setup key is empty"
            case .invalidCharacter: "the setup key contains invalid Base32 characters"
            case .invalidLength: "the setup key has an invalid length"
            case .invalidPadding: "the setup key has invalid padding"
            }
        }
    }

    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)

    /// Decodes an RFC 4648 Base32 string (case-insensitive, whitespace and
    /// hyphens ignored, optional trailing `=` padding).
    public static func decode(_ input: String) throws -> Data {
        let stripped = stripFormatting(input)
        guard !stripped.isEmpty else { throw Failure.empty }

        let unpadded: [UInt8]
        if let firstPad = stripped.firstIndex(of: 0x3D) { // '='
            guard stripped.count.isMultiple(of: 8) else { throw Failure.invalidPadding }
            for index in firstPad..<stripped.count where stripped[index] != 0x3D {
                throw Failure.invalidPadding
            }
            unpadded = Array(stripped[..<firstPad])
        } else {
            unpadded = stripped
        }

        guard !unpadded.isEmpty else { throw Failure.empty }
        let rem = unpadded.count % 8
        if rem == 1 || rem == 3 || rem == 6 {
            throw Failure.invalidLength
        }

        var output = Data()
        output.reserveCapacity((unpadded.count * 5) / 8)
        var buffer: UInt32 = 0
        var bits = 0

        for byte in unpadded {
            let value: UInt32
            switch byte {
            case 0x41...0x5A: value = UInt32(byte - 0x41)          // 'A'...'Z' -> 0...25
            case 0x32...0x37: value = UInt32(byte - 0x32 + 26)     // '2'...'7' -> 26...31
            default: throw Failure.invalidCharacter
            }
            buffer = (buffer << 5) | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((buffer >> bits) & 0xFF))
            }
        }

        guard !output.isEmpty else { throw Failure.empty }
        return output
    }

    /// Encodes bytes as uppercase unpadded RFC 4648 Base32.
    public static func encode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var out: [UInt8] = []
        out.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[Int((buffer >> bits) & 0x1F)])
            }
        }
        if bits > 0 {
            out.append(alphabet[Int((buffer << (5 - bits)) & 0x1F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Validates `input` as RFC 4648 Base32 and returns canonical uppercase
    /// unpadded Base32 (spaces, hyphens and trailing `=` removed).
    public static func normalize(_ input: String) throws -> String {
        _ = try decode(input)
        let stripped = stripFormatting(input)
        let trimmed = stripped.prefix { $0 != 0x3D }
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static func stripFormatting(_ input: String) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(input.utf8.count)
        for byte in input.utf8 {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D, 0x2D: // space, tab, LF, CR, '-'
                continue
            case 0x61...0x7A: // 'a'...'z' -> 'A'...'Z'
                bytes.append(byte - 32)
            default:
                bytes.append(byte)
            }
        }
        return bytes
    }
}

/// Failures reading an `otpauth://totp/...` URI or manual TOTP setup fields.
/// Never carries the raw URI or secret in its description.
public enum TOTPUriError: Error, Equatable, CustomStringConvertible {
    case invalidURI
    case hotpUnsupported
    case unsupportedScheme
    case missingSecret
    case invalidSecret
    case unsupportedAlgorithm(String)
    case invalidDigits
    case invalidPeriod
    case missingLabel

    /// Machine-readable code shared with cross-platform conformance vectors.
    public var reasonCode: String {
        switch self {
        case .invalidURI: "invalid_uri"
        case .hotpUnsupported: "hotp_unsupported"
        case .unsupportedScheme: "unsupported_scheme"
        case .missingSecret: "missing_secret"
        case .invalidSecret: "invalid_secret"
        case .unsupportedAlgorithm: "unsupported_algorithm"
        case .invalidDigits: "invalid_digits"
        case .invalidPeriod: "invalid_period"
        case .missingLabel: "missing_label"
        }
    }

    public var description: String {
        switch self {
        case .invalidURI:
            String(localized: "That authenticator link couldn't be read.", table: "Shared")
        case .hotpUnsupported:
            String(localized: "Counter-based (HOTP) codes aren't supported yet.", table: "Shared")
        case .unsupportedScheme:
            String(localized: "That link isn't a supported authenticator setup code.", table: "Shared")
        case .missingSecret:
            String(localized: "The authenticator setup code is missing its secret key.", table: "Shared")
        case .invalidSecret:
            String(localized: "The setup key isn't valid Base32.", table: "Shared")
        case .unsupportedAlgorithm:
            String(localized: "Only SHA1, SHA256, and SHA512 codes are supported.", table: "Shared")
        case .invalidDigits:
            String(localized: "Only 6-digit and 8-digit codes are supported.", table: "Shared")
        case .invalidPeriod:
            String(localized: "The refresh interval must be between 15 and 300 seconds.", table: "Shared")
        case .missingLabel:
            String(localized: "Enter a service name or account name.", table: "Shared")
        }
    }
}

/// A validated, sanitized `otpauth://totp/...` setup payload.
/// Holds a live shared secret, so its description and reflection never include it.
public struct TOTPUri: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let maxDisplayLength = 128
    public static let validDigits: Set<Int> = [6, 8]
    public static let validPeriodRange = 15...300
    public static let minimumStrongSecretBytes = 16

    public let issuer: String
    public let account: String
    /// Canonical uppercase unpadded RFC 4648 Base32 secret.
    public let secret: String
    public let algorithm: TOTPAlgorithm
    public let digits: Int
    public let period: Int
    /// True when the decoded secret is shorter than 128 bits (16 bytes).
    /// Non-blocking warning so legacy 80-bit secrets still work.
    public let isWeakSecret: Bool

    public var displayTitle: String {
        issuer.isEmpty ? account : issuer
    }

    public var displaySubtitle: String? {
        guard !issuer.isEmpty, !account.isEmpty else { return nil }
        return account
    }

    public init(
        issuer: String,
        account: String,
        secret: String,
        algorithm: TOTPAlgorithm = .sha1,
        digits: Int = 6,
        period: Int = 30
    ) throws {
        let cleanIssuer = Self.sanitizeDisplay(issuer)
        let cleanAccount = Self.sanitizeDisplay(account)
        guard !cleanIssuer.isEmpty || !cleanAccount.isEmpty else { throw TOTPUriError.missingLabel }
        guard Self.validDigits.contains(digits) else { throw TOTPUriError.invalidDigits }
        guard Self.validPeriodRange.contains(period) else { throw TOTPUriError.invalidPeriod }

        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else { throw TOTPUriError.missingSecret }
        let decoded: Data
        let canonicalSecret: String
        do {
            decoded = try Base32.decode(trimmedSecret)
            canonicalSecret = try Base32.normalize(trimmedSecret)
        } catch {
            throw TOTPUriError.invalidSecret
        }

        self.issuer = cleanIssuer
        self.account = cleanAccount
        self.secret = canonicalSecret
        self.algorithm = algorithm
        self.digits = digits
        self.period = period
        self.isWeakSecret = decoded.count < Self.minimumStrongSecretBytes
    }

    /// Strict parser for `otpauth://totp/...` URIs.
    /// Rejects `otpauth://hotp/...`, `otpauth-migration://...`, unknown
    /// algorithms, invalid digits/periods, empty labels, and invalid Base32.
    public static func parse(_ raw: String) throws -> TOTPUri {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            throw TOTPUriError.invalidURI
        }
        guard let scheme = components.scheme?.lowercased() else {
            throw TOTPUriError.invalidURI
        }
        guard scheme == "otpauth" else {
            throw TOTPUriError.unsupportedScheme
        }
        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw TOTPUriError.invalidURI
        }
        if host == "hotp" {
            throw TOTPUriError.hotpUnsupported
        }
        guard host == "totp" else {
            throw TOTPUriError.invalidURI
        }

        let rawPath = components.path.hasPrefix("/") ? String(components.path.dropFirst()) : components.path
        let pathIssuer: String
        let pathAccount: String
        if let colon = rawPath.firstIndex(of: ":") {
            pathIssuer = sanitizeDisplay(String(rawPath[..<colon]))
            pathAccount = sanitizeDisplay(String(rawPath[rawPath.index(after: colon)...]))
        } else {
            pathIssuer = ""
            pathAccount = sanitizeDisplay(rawPath)
        }

        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let key = item.name.lowercased()
            if params[key] == nil {
                params[key] = item.value ?? ""
            }
        }

        let queryIssuer = params["issuer"].map(sanitizeDisplay) ?? ""
        let issuer = queryIssuer.isEmpty ? pathIssuer : queryIssuer
        let account = pathAccount

        guard let rawSecret = params["secret"], !rawSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TOTPUriError.missingSecret
        }

        let algorithm: TOTPAlgorithm
        if let rawAlg = params["algorithm"] {
            guard let parsed = TOTPAlgorithm(caseInsensitive: rawAlg) else {
                throw TOTPUriError.unsupportedAlgorithm(rawAlg)
            }
            algorithm = parsed
        } else {
            algorithm = .sha1
        }

        let digits: Int
        if let rawDigits = params["digits"] {
            guard let parsed = Int(rawDigits.trimmingCharacters(in: .whitespacesAndNewlines)),
                  validDigits.contains(parsed) else {
                throw TOTPUriError.invalidDigits
            }
            digits = parsed
        } else {
            digits = 6
        }

        let period: Int
        if let rawPeriod = params["period"] {
            guard let parsed = Int(rawPeriod.trimmingCharacters(in: .whitespacesAndNewlines)),
                  validPeriodRange.contains(parsed) else {
                throw TOTPUriError.invalidPeriod
            }
            period = parsed
        } else {
            period = 30
        }

        return try TOTPUri(
            issuer: issuer,
            account: account,
            secret: rawSecret,
            algorithm: algorithm,
            digits: digits,
            period: period
        )
    }

    /// Strips control characters and Unicode BiDi-override / invisible control
    /// scalars, collapses whitespace to single spaces, and caps at 128 chars.
    public static func sanitizeDisplay(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                scalars.append(" ")
            case _ where hiddenControls.contains(scalar.value):
                continue
            default:
                scalars.append(scalar)
            }
        }
        let collapsed = String(scalars).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count > maxDisplayLength ? String(collapsed.prefix(maxDisplayLength)) : collapsed
    }

    private static let hiddenControls = Set<UInt32>([0x200E, 0x200F, 0x061C, 0x200B, 0x2060, 0xFEFF, 0x00AD])
        .union(0x202A...0x202E)
        .union(0x2066...0x2069)
        .union(0xE0000...0xE007F)

    public var description: String {
        "TOTPUri(issuer: \(issuer), account: \(account), algorithm: \(algorithm.rawValue), digits: \(digits), period: \(period), secret: [redacted])"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: [
            "issuer": issuer,
            "account": account,
            "algorithm": algorithm,
            "digits": digits,
            "period": period,
        ])
    }
}
