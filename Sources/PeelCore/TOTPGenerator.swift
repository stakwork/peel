import CryptoKit
import Foundation

/// RFC 6238 / RFC 4226 TOTP generator over CryptoKit.
public enum TOTPGenerator {
    /// Clock drift threshold (in seconds) above which verification codes may
    /// fail and the UI warns the person to check automatic date & time.
    public static let clockSkewThreshold: TimeInterval = 15

    /// Generates a zero-padded TOTP code for raw secret bytes at `date`.
    public static func code(
        secret: Data,
        algorithm: TOTPAlgorithm = .sha1,
        digits: Int = 6,
        period: Int = 30,
        at date: Date = .now
    ) throws -> String {
        guard !secret.isEmpty else { throw TOTPUriError.missingSecret }
        guard TOTPUri.validDigits.contains(digits) else { throw TOTPUriError.invalidDigits }
        guard TOTPUri.validPeriodRange.contains(period) else { throw TOTPUriError.invalidPeriod }

        var keyBytes = Array(secret)
        defer {
            keyBytes.withUnsafeMutableBytes { ptr in
                _ = ptr.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
        let key = SymmetricKey(data: keyBytes)
        let step = counter(at: date, period: period)
        let counterBytes = withUnsafeBytes(of: step.bigEndian) { Data($0) }

        let digest: [UInt8]
        switch algorithm {
        case .sha1:
            digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: counterBytes, using: key))
        case .sha256:
            digest = Array(HMAC<SHA256>.authenticationCode(for: counterBytes, using: key))
        case .sha512:
            digest = Array(HMAC<SHA512>.authenticationCode(for: counterBytes, using: key))
        }

        let offset = Int(digest[digest.count - 1] & 0x0F)
        let binary =
            (UInt32(digest[offset] & 0x7F) << 24)
            | (UInt32(digest[offset + 1]) << 16)
            | (UInt32(digest[offset + 2]) << 8)
            | UInt32(digest[offset + 3])

        let modulus: UInt32 = digits == 8 ? 100_000_000 : 1_000_000
        let otp = binary % modulus
        let raw = String(otp)
        if raw.count < digits {
            return String(repeating: "0", count: digits - raw.count) + raw
        }
        return raw
    }

    /// Generates a TOTP code from a Base32 secret string at `date`.
    public static func code(
        secretBase32: String,
        algorithm: TOTPAlgorithm = .sha1,
        digits: Int = 6,
        period: Int = 30,
        at date: Date = .now
    ) throws -> String {
        let decoded = try Base32.decode(secretBase32)
        return try code(secret: decoded, algorithm: algorithm, digits: digits, period: period, at: date)
    }

    /// Generates a TOTP code for an `AuthenticatorEntry` at `date`.
    public static func code(for entry: AuthenticatorEntry, at date: Date = .now) throws -> String {
        try code(
            secretBase32: entry.secret,
            algorithm: entry.algorithm,
            digits: entry.digits,
            period: entry.period,
            at: date
        )
    }

    /// Generates a TOTP code for a `TOTPUri` preview (e.g., confirmation sheet) at `date`.
    public static func code(for uri: TOTPUri, at date: Date = .now) throws -> String {
        try code(
            secretBase32: uri.secret,
            algorithm: uri.algorithm,
            digits: uri.digits,
            period: uri.period,
            at: date
        )
    }

    /// RFC 6238 moving factor `T = floor(unixSeconds / period)` (T0 = 0).
    public static func counter(at date: Date, period: Int = 30) -> UInt64 {
        let safePeriod = max(1, period)
        let seconds = Int64(floor(date.timeIntervalSince1970))
        return UInt64(max(0, seconds)) / UInt64(safePeriod)
    }

    /// Whole seconds remaining (`1...period`) before the current code rotates.
    public static func remainingSeconds(at date: Date, period: Int = 30) -> Int {
        let safePeriod = max(1, period)
        let seconds = Int64(floor(date.timeIntervalSince1970))
        let mod = Int(((seconds % Int64(safePeriod)) + Int64(safePeriod)) % Int64(safePeriod))
        return safePeriod - mod
    }

    /// Fractional time remaining in `(0...1]` for a countdown ring.
    public static func progress(at date: Date, period: Int = 30) -> Double {
        let safePeriod = Double(max(1, period))
        let elapsed = date.timeIntervalSince1970.truncatingRemainder(dividingBy: safePeriod)
        let positive = elapsed < 0 ? elapsed + safePeriod : elapsed
        return max(0, min(1, (safePeriod - positive) / safePeriod))
    }

    /// Formats a 6-digit code as `"123 456"` or an 8-digit code as `"1234 5678"`
    /// for display. Clipboard copies always use the raw unspaced digits.
    public static func formatCode(_ code: String) -> String {
        let mid = code.count / 2
        guard mid > 0, code.count.isMultiple(of: 2) else { return code }
        let split = code.index(code.startIndex, offsetBy: mid)
        return "\(code[..<split]) \(code[split...])"
    }

    /// Signed offset (`deviceDate - serverDate`) in seconds.
    public static func clockSkew(deviceDate: Date, serverDate: Date) -> TimeInterval {
        deviceDate.timeIntervalSince(serverDate)
    }

    /// True when the device clock differs from server time by more than `threshold` seconds.
    public static func hasSignificantClockSkew(
        deviceDate: Date,
        serverDate: Date,
        threshold: TimeInterval = clockSkewThreshold
    ) -> Bool {
        abs(clockSkew(deviceDate: deviceDate, serverDate: serverDate)) > threshold
    }

    /// Parses an HTTP `Date` header (RFC 7231 IMF-fixdate, e.g. `"Tue, 16 Dec 2026 08:15:03 GMT"`).
    public static func parseHTTPDate(_ header: String) -> Date? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }
}
