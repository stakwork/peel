import Foundation

/// Asks the mixer whether an invite's code can still be used, on the invite
/// screen, so a used or cancelled invite is found before a name and two PINs
/// are typed. It never redeems the code (that stays `Account.signup`'s), and
/// it fails open: a mixer without the route, or one that cannot be reached,
/// lets the user go on, and the register stays the final word.
///
/// The code is a secret: it is only in the POST body, never in a URL, a log
/// line or an event.
public enum InviteCheck {
    public enum Outcome: Equatable, Sendable {
        case valid
        case invalid
        case rateLimited
        /// No connection on this device: the user may try again.
        case offline
        /// The endpoint could not answer; the reason names no code.
        case unavailable(String)

        /// The one log line for this outcome.
        public var logLine: String {
            switch self {
            case .valid: "invite check: valid"
            case .invalid: "invite check: invalid"
            case .rateLimited: "invite check: unavailable(rate limited)"
            case .offline: "invite check: unavailable(offline)"
            case .unavailable(let reason): "invite check: unavailable(\(reason))"
            }
        }
    }

    /// One POST of a JSON body: the status and body of whatever answered.
    public typealias Post = @Sendable (_ url: URL, _ body: Data) async throws -> (status: Int, data: Data)

    /// The mixer's HTTPS endpoint for an invite's server (the MQTT broker,
    /// `host[:port]`): `mqtt-broker.<rest>` is served by `https://mixer.<rest>`,
    /// port dropped. Any other host (loopback, an IP, another naming) has no
    /// URL, and the server check is skipped.
    public static func checkURL(forServer server: String) -> URL? {
        var host = server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let colon = host.lastIndex(of: ":"), !host.hasSuffix("]") { host = String(host[..<colon]) }
        while host.hasSuffix(".") { host.removeLast() }
        let prefix = "mqtt-broker."
        guard host.hasPrefix(prefix) else { return nil }
        let rest = String(host.dropFirst(prefix.count))
        guard !rest.isEmpty, rest.contains("."), TribeLink.isPlainHost(rest), !rest.contains(":") else { return nil }
        return URL(string: "https://mixer.\(rest)/api/invite/check")
    }

    /// What an answer means: 200 with `{"valid": bool}`; 429 rate-limited;
    /// 404/405 an older mixer without the route; the rest cannot be used.
    static func outcome(status: Int, body: Data) -> Outcome {
        switch status {
        case 200:
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let valid = object["valid"] as? Bool else { return .unavailable("unreadable answer") }
            return valid ? .valid : .invalid
        case 429: return .rateLimited
        case 404, 405: return .unavailable("no route")
        default: return .unavailable("status \(status)")
        }
    }

    /// Whether the mixer says `code` can still be used. Nothing is sent for a
    /// server with no mixer URL or a code that is not 64 hex characters.
    /// `post` is the HTTP call, replaceable in a test.
    public static func check(code: String, server: String, post: Post = InviteCheck.send) async -> Outcome {
        guard let url = checkURL(forServer: server) else { return .unavailable("no mixer for this server") }
        guard code.count == 64, code.allSatisfy(\.isHexDigit) else { return .unavailable("code format") }
        guard let body = try? JSONSerialization.data(withJSONObject: ["code": code]) else { return .unavailable("body") }
        do {
            let (status, data) = try await post(url, body)
            return outcome(status: status, body: data)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return .offline
            case .timedOut: return .unavailable("timeout")
            case .cannotFindHost, .dnsLookupFailed: return .unavailable("dns")
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return .unavailable("tls")
            default: return .unavailable("network")
            }
        } catch {
            return .unavailable("network")
        }
    }

    private static let session = Web.session(requestTimeout: 10, resourceTimeout: 10) { _, _ in nil }

    /// The real POST: no redirect, no cache, no cookies, 10 s, a small reply.
    @Sendable public static func send(_ url: URL, _ body: Data) async throws -> (status: Int, data: Data) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let (data, response) = try await Web.Transfer(limit: 10_000, what: "the invite check", progress: nil, accepting: Set(100..<600))
            .run(session.dataTask(with: request))
        return (response.statusCode, data)
    }

    /// The checks that need no network, in order: the text parses as an
    /// invite, has a code, names a server Peel can use, and names an inviter.
    static func validateLocally(_ text: String) throws -> Engine.Invite {
        guard let invite = try? Engine.parseInvite(text) else {
            throw PeelError(String(localized: "That doesn't look like a Sphinx invite.", table: "Shared"))
        }
        guard !invite.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PeelError(String(localized: "That doesn't look like a Sphinx invite.", table: "Shared"))
        }
        guard let server = invite.server, (try? ServerAddress.named(server)) != nil else {
            throw PeelError(String(localized: "the invite does not say which server to use", table: "Shared"))
        }
        guard invite.inviterContactInfo.flatMap(ContactCode.contactInfo) != nil else {
            throw Engine.Failure.inviteWithoutInviter
        }
        return invite
    }

    /// The whole check for the invite screen: local checks, then the mixer.
    /// Throws the words to show; returns when the user may go on.
    public static func run(_ text: String, post: Post = InviteCheck.send, log: @Sendable (String) -> Void = { _ in }) async throws {
        let invite = try validateLocally(text)
        let outcome = await check(code: invite.code, server: invite.server ?? "", post: post)
        try accept(outcome, log: log)
    }

    /// Logs the outcome, and throws for the ones that keep the user here.
    static func accept(_ outcome: Outcome, log: @Sendable (String) -> Void = { _ in }) throws {
        log(outcome.logLine)
        switch outcome {
        case .valid, .unavailable: return
        case .invalid:
            throw PeelError(String(localized: "This invite has already been used or cancelled. Ask for a new one.", table: "Shared"))
        case .rateLimited:
            throw PeelError(String(localized: "Too many tries. Wait a minute and try again.", table: "Shared"))
        case .offline:
            throw PeelError(String(localized: "Couldn't check your invite. Check your connection and try again.", table: "Shared"))
        }
    }
}
