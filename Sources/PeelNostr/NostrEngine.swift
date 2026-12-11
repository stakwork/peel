import Foundation
import PeelCore

/// Connection details for a Peel Nostr relay: either the Mac local `NostrSidecar`
/// (`http://127.0.0.1:<port>`) or Peel Home's `/nostr/*` peer port (`https://<host>:<port>`).
/// Never exposes its Bearer token in descriptions or mirrors.
public struct NostrRelayEndpoint: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let baseURL: URL
    public let token: String

    /// Returns nil unless `baseURL` is `https://` or an exact loopback `http://` address
    /// (`127.0.0.1`, `localhost`, `::1`) and `token` is non-empty.
    public init?(baseURL: URL, token: String) {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty, MessagingPluginContext.isAllowedRelayURL(baseURL) else { return nil }
        self.baseURL = baseURL
        self.token = trimmedToken
    }

    public var isLoopback: Bool {
        guard let host = baseURL.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    public var description: String { baseURL.absoluteString }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["baseURL": baseURL], displayStyle: .struct) }
}

// MARK: - Relay Wire DTOs (plan.md Contracts §3 & home/nostr/relay.mjs)

public struct NostrAuthStatus: Codable, Sendable, Equatable {
    public var connected: Bool
    public var pubkey: String?
    public var npub: String?
    public var mode: String?
    public var relays: [String]
    public var blossomServers: [String]
    public var error: String?

    public init(
        connected: Bool = false,
        pubkey: String? = nil,
        npub: String? = nil,
        mode: String? = nil,
        relays: [String] = [],
        blossomServers: [String] = [],
        error: String? = nil
    ) {
        self.connected = connected
        self.pubkey = pubkey
        self.npub = npub
        self.mode = mode
        self.relays = relays
        self.blossomServers = blossomServers
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case connected, pubkey, npub, mode, relays, blossomServers, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        connected = try c.decodeIfPresent(Bool.self, forKey: .connected) ?? false
        pubkey = try c.decodeIfPresent(String.self, forKey: .pubkey)
        npub = try c.decodeIfPresent(String.self, forKey: .npub)
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        relays = try c.decodeIfPresent([String].self, forKey: .relays) ?? []
        blossomServers = try c.decodeIfPresent([String].self, forKey: .blossomServers) ?? []
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct NostrKeyAuthResult: Codable, Sendable, Equatable {
    public var connected: Bool
    public var pubkey: String
    public var npub: String
    public var mode: String

    public init(connected: Bool, pubkey: String, npub: String, mode: String = "local") {
        self.connected = connected
        self.pubkey = pubkey
        self.npub = npub
        self.mode = mode
    }
}

public struct NostrBunkerAuthResult: Codable, Sendable, Equatable {
    public var connected: Bool
    public var pubkey: String?
    public var npub: String?
    public var nostrConnectUri: String?
    public var mode: String

    public init(
        connected: Bool,
        pubkey: String? = nil,
        npub: String? = nil,
        nostrConnectUri: String? = nil,
        mode: String = "nip46"
    ) {
        self.connected = connected
        self.pubkey = pubkey
        self.npub = npub
        self.nostrConnectUri = nostrConnectUri
        self.mode = mode
    }
}

public struct NostrConfigResult: Codable, Sendable, Equatable {
    public var relays: [String]
    public var blossomServers: [String]

    public init(relays: [String], blossomServers: [String]) {
        self.relays = relays
        self.blossomServers = blossomServers
    }
}

public struct NostrChatSummary: Codable, Sendable, Equatable, Identifiable {
    public var chatId: String
    public var kind: String
    public var pubkey: String?
    public var npub: String?
    public var name: String?
    public var displayName: String?
    public var picture: String?
    public var nip05: String?
    public var dmRelays: [String]?
    public var participants: [String]?
    public var subject: String?
    public var updatedAt: Int64?
    public var relay: String?
    public var relayHost: String?
    public var groupId: String?
    public var about: String?
    public var joinedAt: Int64?

    public var id: String { chatId }

    public var isGroup: Bool { kind == "group" || kind == "nip29" || NostrChatID.isGroup(chatId) }

    /// Best display name for upserting into `contact.alias`.
    public var resolvedName: String? {
        for candidate in [name, displayName, subject, nip05, npub, groupId] {
            if let clean = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
                return clean
            }
        }
        return nil
    }

    public init(
        chatId: String,
        kind: String,
        pubkey: String? = nil,
        npub: String? = nil,
        name: String? = nil,
        displayName: String? = nil,
        picture: String? = nil,
        nip05: String? = nil,
        dmRelays: [String]? = nil,
        participants: [String]? = nil,
        subject: String? = nil,
        updatedAt: Int64? = nil,
        relay: String? = nil,
        relayHost: String? = nil,
        groupId: String? = nil,
        about: String? = nil,
        joinedAt: Int64? = nil
    ) {
        self.chatId = chatId
        self.kind = kind
        self.pubkey = pubkey
        self.npub = npub
        self.name = name
        self.displayName = displayName
        self.picture = picture
        self.nip05 = nip05
        self.dmRelays = dmRelays
        self.participants = participants
        self.subject = subject
        self.updatedAt = updatedAt
        self.relay = relay
        self.relayHost = relayHost
        self.groupId = groupId
        self.about = about
        self.joinedAt = joinedAt
    }
}

public struct NostrNip29Group: Codable, Sendable, Equatable, Identifiable {
    public var chatId: String
    public var groupId: String
    public var relay: String
    public var relayHost: String
    public var name: String
    public var about: String?
    public var picture: String?
    public var isPrivate: Bool?
    public var isClosed: Bool?
    public var joinedAt: Int64?

    public var id: String { chatId }

    enum CodingKeys: String, CodingKey {
        case chatId, groupId, relay, relayHost, name, about, picture, joinedAt
        case isPrivate = "private"
        case isClosed = "closed"
    }

    public init(
        chatId: String,
        groupId: String,
        relay: String,
        relayHost: String,
        name: String,
        about: String? = nil,
        picture: String? = nil,
        isPrivate: Bool? = nil,
        isClosed: Bool? = nil,
        joinedAt: Int64? = nil
    ) {
        self.chatId = chatId
        self.groupId = groupId
        self.relay = relay
        self.relayHost = relayHost
        self.name = name
        self.about = about
        self.picture = picture
        self.isPrivate = isPrivate
        self.isClosed = isClosed
        self.joinedAt = joinedAt
    }
}

public struct NostrNip29GroupList: Codable, Sendable, Equatable {
    public var relay: String
    public var relayHost: String
    public var groups: [NostrNip29Group]

    public init(relay: String, relayHost: String, groups: [NostrNip29Group]) {
        self.relay = relay
        self.relayHost = relayHost
        self.groups = groups
    }
}

public struct NostrNip29JoinResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var chatId: String
    public var group: NostrNip29Group
    public var eventId: String

    public init(ok: Bool = true, chatId: String, group: NostrNip29Group, eventId: String) {
        self.ok = ok
        self.chatId = chatId
        self.group = group
        self.eventId = eventId
    }
}

public struct NostrNip29LeaveResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var chatId: String
    public var eventId: String

    public init(ok: Bool = true, chatId: String, eventId: String) {
        self.ok = ok
        self.chatId = chatId
        self.eventId = eventId
    }
}

/// Canonical event record emitted by `nostr-relay` (`events.ndjson`, `GET /nostr/events`,
/// and `WSS /nostr/stream`).
public struct NostrEvent: Codable, Sendable, Equatable {
    public var seq: Int64
    public var receivedAt: Int64?
    public var type: String
    public var `protocol`: String?
    public var chatId: String
    public var nostrEventId: String?
    public var senderPubkey: String?
    public var fromMe: Bool
    public var timestamp: Int64
    public var text: String?
    public var replyTo: String?
    public var attachments: [SignalAttachmentRef]?
    public var customEmojis: [NostrCustomEmoji]?
    public var targetEventId: String?
    public var emoji: String?

    public init(
        seq: Int64,
        receivedAt: Int64? = nil,
        type: String,
        protocol: String? = nil,
        chatId: String,
        nostrEventId: String? = nil,
        senderPubkey: String? = nil,
        fromMe: Bool = false,
        timestamp: Int64,
        text: String? = nil,
        replyTo: String? = nil,
        attachments: [SignalAttachmentRef]? = nil,
        customEmojis: [NostrCustomEmoji]? = nil,
        targetEventId: String? = nil,
        emoji: String? = nil
    ) {
        self.seq = seq
        self.receivedAt = receivedAt
        self.type = type
        self.protocol = `protocol`
        self.chatId = chatId
        self.nostrEventId = nostrEventId
        self.senderPubkey = senderPubkey
        self.fromMe = fromMe
        self.timestamp = timestamp
        self.text = text
        self.replyTo = replyTo
        self.attachments = attachments
        self.customEmojis = customEmojis
        self.targetEventId = targetEventId
        self.emoji = emoji
    }
}

public struct NostrEventsPage: Codable, Sendable, Equatable {
    public var events: [NostrEvent]
    public var nextSeq: Int64
    public var hasMore: Bool

    public init(events: [NostrEvent], nextSeq: Int64, hasMore: Bool) {
        self.events = events
        self.nextSeq = nextSeq
        self.hasMore = hasMore
    }
}

public struct NostrSendResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var eventId: String
    public var chatId: String
    public var `protocol`: String
    public var seq: Int64

    public init(ok: Bool = true, eventId: String, chatId: String, protocol: String, seq: Int64) {
        self.ok = ok
        self.eventId = eventId
        self.chatId = chatId
        self.protocol = `protocol`
        self.seq = seq
    }
}

public struct NostrActionResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var eventId: String
    public var seq: Int64

    public init(ok: Bool = true, eventId: String, seq: Int64) {
        self.ok = ok
        self.eventId = eventId
        self.seq = seq
    }
}

public struct NostrUploadedAttachment: Codable, Sendable, Equatable {
    public var id: String
    public var url: String
    public var mimeType: String
    public var size: Int64
    public var sha256: String
    public var encryptedSha256: String?
    public var encryptionKey: String?
    public var nonce: String?
    public var filename: String?

    public init(
        id: String,
        url: String,
        mimeType: String,
        size: Int64,
        sha256: String,
        encryptedSha256: String? = nil,
        encryptionKey: String? = nil,
        nonce: String? = nil,
        filename: String? = nil
    ) {
        self.id = id
        self.url = url
        self.mimeType = mimeType
        self.size = size
        self.sha256 = sha256
        self.encryptedSha256 = encryptedSha256
        self.encryptionKey = encryptionKey
        self.nonce = nonce
        self.filename = filename
    }
}

/// A frame pushed by `WSS /nostr/stream`.
public enum NostrStreamFrame: Sendable, Equatable {
    case event(NostrEvent)
    case status(NostrAuthStatus)

    private struct Envelope: Decodable {
        var type: String
        var event: NostrEvent?
    }

    public static func decode(from data: Data) throws -> NostrStreamFrame? {
        let decoder = JSONDecoder()
        let env = try decoder.decode(Envelope.self, from: data)
        switch env.type {
        case "event":
            guard let event = env.event else { return nil }
            return .event(event)
        case "status":
            let status = try decoder.decode(NostrAuthStatus.self, from: data)
            return .status(status)
        default:
            return nil
        }
    }
}

// MARK: - Transport Abstraction

/// Network interface to the Peel Nostr relay (`/nostr/*`), injected into `NostrEngine`
/// so unit tests can drive the engine with an in-memory mock without launching Node or network.
public protocol NostrRelayTransport: Sendable {
    func authWithKey(nsec: String?, hex: String?, mnemonic: String?, generate: Bool) async throws -> NostrKeyAuthResult
    func authWithBunker(uri: String?, startQr: Bool, relays: [String]?, name: String?) async throws -> NostrBunkerAuthResult
    func authStatus() async throws -> NostrAuthStatus
    func logout() async throws
    func updateConfig(relays: [String]?, blossomServers: [String]?) async throws -> NostrConfigResult
    func listChats() async throws -> [NostrChatSummary]
    func fetchEvents(after seq: Int64, limit: Int) async throws -> NostrEventsPage
    func listNip29Groups(relay: String) async throws -> NostrNip29GroupList
    func joinNip29Group(relay: String, groupId: String, inviteCode: String?, name: String?) async throws -> NostrNip29JoinResult
    func leaveNip29Group(chatId: String) async throws -> NostrNip29LeaveResult
    func sendMessage(
        chatId: String?,
        participants: [String]?,
        subject: String?,
        text: String?,
        replyTo: String?,
        attachments: [String],
        customEmojis: [NostrCustomEmoji],
        legacyNip04Fallback: Bool
    ) async throws -> NostrSendResult
    func sendReaction(chatId: String, targetEventId: String, emoji: String, targetPubkey: String?) async throws -> NostrActionResult
    func deleteMessage(chatId: String, targetEventId: String) async throws -> NostrActionResult
    func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> NostrUploadedAttachment
    func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?)
    func openStream(after seq: Int64) async throws -> AsyncThrowingStream<NostrStreamFrame, any Error>
}

// MARK: - Default HTTP + WebSocket Relay Client

/// Concrete `NostrRelayTransport` speaking to `nostr-relay` over HTTP/TLS + WebSocket.
/// Uses an ephemeral `Web.session` with no cookies, no URL cache, and no redirects.
public final class HTTPNostrRelayClient: NostrRelayTransport, Sendable {
    public let endpoint: NostrRelayEndpoint
    private let session: URLSession

    public init(endpoint: NostrRelayEndpoint) {
        self.endpoint = endpoint
        self.session = Web.session(
            requestTimeout: 30,
            resourceTimeout: 120,
            direct: endpoint.isLoopback
        ) { _, _ in nil }
    }

    private func url(path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) else {
            throw PeelError("invalid Nostr relay URL")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw PeelError("could not build Nostr relay URL for \(path)") }
        return url
    }

    private func request(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = "application/json"
    ) throws -> URLRequest {
        var req = URLRequest(url: try url(path: path, query: query))
        req.httpMethod = method
        req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        req.httpBody = body
        return req
    }

    private func performJSON<T: Decodable>(_ req: URLRequest, expecting statuses: Set<Int> = [200]) async throws -> T {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PeelError("Nostr relay returned a non-HTTP response")
        }
        guard statuses.contains(http.statusCode) else {
            throw PeelError("Nostr relay refused \(req.url?.path ?? "request") (HTTP \(http.statusCode))")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func performEmpty(_ req: URLRequest, expecting statuses: Set<Int> = [200]) async throws {
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PeelError("Nostr relay returned a non-HTTP response")
        }
        guard statuses.contains(http.statusCode) else {
            throw PeelError("Nostr relay refused \(req.url?.path ?? "request") (HTTP \(http.statusCode))")
        }
    }

    public func authWithKey(nsec: String?, hex: String?, mnemonic: String?, generate: Bool) async throws -> NostrKeyAuthResult {
        struct Body: Encodable {
            var nsec: String?
            var hex: String?
            var mnemonic: String?
            var generate: Bool?
        }
        let body = try JSONEncoder().encode(Body(
            nsec: nsec,
            hex: hex,
            mnemonic: mnemonic,
            generate: generate ? true : nil
        ))
        let req = try request(method: "POST", path: "/nostr/auth/key", body: body)
        return try await performJSON(req)
    }

    public func authWithBunker(uri: String?, startQr: Bool, relays: [String]?, name: String?) async throws -> NostrBunkerAuthResult {
        struct Body: Encodable {
            var uri: String?
            var startQr: Bool?
            var relays: [String]?
            var name: String?
        }
        let body = try JSONEncoder().encode(Body(
            uri: uri,
            startQr: startQr ? true : nil,
            relays: relays,
            name: name
        ))
        let req = try request(method: "POST", path: "/nostr/auth/bunker", body: body)
        return try await performJSON(req)
    }

    public func authStatus() async throws -> NostrAuthStatus {
        let req = try request(method: "GET", path: "/nostr/auth/status", contentType: nil)
        return try await performJSON(req)
    }

    public func logout() async throws {
        let req = try request(method: "POST", path: "/nostr/auth/logout", body: Data("{}".utf8))
        try await performEmpty(req)
    }

    public func updateConfig(relays: [String]?, blossomServers: [String]?) async throws -> NostrConfigResult {
        struct Body: Encodable {
            var relays: [String]?
            var blossomServers: [String]?
        }
        let body = try JSONEncoder().encode(Body(relays: relays, blossomServers: blossomServers))
        let req = try request(method: "PUT", path: "/nostr/config", body: body)
        return try await performJSON(req)
    }

    public func listChats() async throws -> [NostrChatSummary] {
        struct Response: Decodable { var chats: [NostrChatSummary] }
        let req = try request(method: "GET", path: "/nostr/chats", contentType: nil)
        let response: Response = try await performJSON(req)
        return response.chats
    }

    public func fetchEvents(after seq: Int64, limit: Int) async throws -> NostrEventsPage {
        let req = try request(
            method: "GET",
            path: "/nostr/events",
            query: [
                URLQueryItem(name: "after", value: String(max(seq, 0))),
                URLQueryItem(name: "limit", value: String(max(1, min(limit, 1000)))),
            ],
            contentType: nil
        )
        return try await performJSON(req)
    }

    public func listNip29Groups(relay: String) async throws -> NostrNip29GroupList {
        let req = try request(
            method: "GET",
            path: "/nostr/groups/nip29",
            query: [URLQueryItem(name: "relay", value: relay)],
            contentType: nil
        )
        return try await performJSON(req)
    }

    public func joinNip29Group(relay: String, groupId: String, inviteCode: String?, name: String?) async throws -> NostrNip29JoinResult {
        struct Body: Encodable {
            var relay: String
            var groupId: String
            var inviteCode: String?
            var name: String?
        }
        let body = try JSONEncoder().encode(Body(relay: relay, groupId: groupId, inviteCode: inviteCode, name: name))
        let req = try request(method: "POST", path: "/nostr/groups/nip29/join", body: body)
        return try await performJSON(req)
    }

    public func leaveNip29Group(chatId: String) async throws -> NostrNip29LeaveResult {
        struct Body: Encodable { var chatId: String }
        let body = try JSONEncoder().encode(Body(chatId: chatId))
        let req = try request(method: "POST", path: "/nostr/groups/nip29/leave", body: body)
        return try await performJSON(req)
    }

    public func sendMessage(
        chatId: String?,
        participants: [String]?,
        subject: String?,
        text: String?,
        replyTo: String?,
        attachments: [String],
        customEmojis: [NostrCustomEmoji],
        legacyNip04Fallback: Bool
    ) async throws -> NostrSendResult {
        struct Body: Encodable {
            var chatId: String?
            var participants: [String]?
            var subject: String?
            var text: String?
            var replyTo: String?
            var attachments: [String]?
            var customEmojis: [NostrCustomEmoji]?
            var legacyNip04Fallback: Bool?
        }
        let body = try JSONEncoder().encode(Body(
            chatId: chatId,
            participants: participants,
            subject: subject,
            text: text,
            replyTo: replyTo,
            attachments: attachments.isEmpty ? nil : attachments,
            customEmojis: customEmojis.isEmpty ? nil : customEmojis,
            legacyNip04Fallback: legacyNip04Fallback ? true : nil
        ))
        let req = try request(method: "POST", path: "/nostr/send", body: body)
        return try await performJSON(req)
    }

    public func sendReaction(chatId: String, targetEventId: String, emoji: String, targetPubkey: String?) async throws -> NostrActionResult {
        struct Body: Encodable {
            var chatId: String
            var targetEventId: String
            var emoji: String
            var targetPubkey: String?
        }
        let body = try JSONEncoder().encode(Body(
            chatId: chatId,
            targetEventId: targetEventId,
            emoji: emoji,
            targetPubkey: targetPubkey
        ))
        let req = try request(method: "POST", path: "/nostr/react", body: body)
        return try await performJSON(req)
    }

    public func deleteMessage(chatId: String, targetEventId: String) async throws -> NostrActionResult {
        struct Body: Encodable {
            var chatId: String
            var targetEventId: String
        }
        let body = try JSONEncoder().encode(Body(chatId: chatId, targetEventId: targetEventId))
        let req = try request(method: "POST", path: "/nostr/delete", body: body)
        return try await performJSON(req)
    }

    public func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> NostrUploadedAttachment {
        var req = try request(method: "POST", path: "/nostr/attachments", body: data, contentType: mimeType)
        if let filename, !filename.isEmpty {
            let safe = filename.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            req.setValue(safe, forHTTPHeaderField: "X-Filename")
        }
        return try await performJSON(req, expecting: [200, 201])
    }

    public func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
        guard NostrEngine.isValidAttachmentID(id) else {
            throw PeelError("invalid Nostr attachment ID")
        }
        let req = try request(method: "GET", path: "/nostr/attachments/\(id)", contentType: nil)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PeelError("Nostr relay returned a non-HTTP response")
        }
        guard http.statusCode == 200 else {
            throw PeelError("Nostr relay refused attachment download (HTTP \(http.statusCode))")
        }
        let mimeType = http.value(forHTTPHeaderField: "Content-Type")
        let disposition = http.value(forHTTPHeaderField: "Content-Disposition")
        let filename = Self.parseFilename(fromContentDisposition: disposition)
        return (data, mimeType, filename)
    }

    public func openStream(after seq: Int64) async throws -> AsyncThrowingStream<NostrStreamFrame, any Error> {
        let httpURL = try url(
            path: "/nostr/stream",
            query: [URLQueryItem(name: "after", value: String(max(seq, 0)))]
        )
        guard var components = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
            throw PeelError("invalid Nostr WebSocket URL")
        }
        components.scheme = (components.scheme?.lowercased() == "https") ? "wss" : "ws"
        guard let wsURL = components.url else { throw PeelError("invalid Nostr WebSocket URL") }

        var req = URLRequest(url: wsURL)
        req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: req)
        task.resume()

        return AsyncThrowingStream { continuation in
            let reader = Task {
                defer { task.cancel(with: .normalClosure, reason: nil) }
                while !Task.isCancelled {
                    do {
                        let message = try await task.receive()
                        let data: Data
                        switch message {
                        case .string(let text): data = Data(text.utf8)
                        case .data(let raw): data = raw
                        @unknown default: continue
                        }
                        if let frame = try NostrStreamFrame.decode(from: data) {
                            continuation.yield(frame)
                        }
                    } catch {
                        if Task.isCancelled {
                            continuation.finish()
                        } else {
                            continuation.finish(throwing: error)
                        }
                        return
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                reader.cancel()
                task.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    private static func parseFilename(fromContentDisposition header: String?) -> String? {
        guard let header, let range = header.range(of: "filename=\"") else { return nil }
        let rest = header[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end]).nilIfEmpty
    }
}

// MARK: - NostrEngine Actor

/// Manages Nostr account auth, live WebSocket streaming, NIP-17/NIP-04/NIP-29
/// messaging, and encrypted media caching against a Peel Nostr relay (Mac local
/// `NostrSidecar` or Peel Home `/nostr/*`), persisting contacts and messages into
/// `Storage` under `transport = "nostr"`.
///
/// Strictly isolated from Sphinx `Engine` and `sphinxrs`.
public actor NostrEngine {
    public enum Event: Sendable, Equatable {
        case authStatus(NostrAuthStatus)
        case message(Message)
        case reaction(chatId: String, targetEventId: String, reactions: [SignalReaction])
        case deleted(Message)
        case error(String)
    }

    public let storage: Storage
    private let client: any NostrRelayTransport
    private let mediaDirectory: URL
    private var streamTask: Task<Void, Never>?
    private var closed = false
    private let eventsStream: AsyncStream<Event>
    private let emit: AsyncStream<Event>.Continuation

    public private(set) var authStatus: NostrAuthStatus = NostrAuthStatus()

    public var events: AsyncStream<Event> { eventsStream }

    public init(storage: Storage, endpoint: NostrRelayEndpoint) {
        self.init(storage: storage, client: HTTPNostrRelayClient(endpoint: endpoint))
    }

    public init(storage: Storage, client: any NostrRelayTransport) {
        self.storage = storage
        self.client = client
        self.mediaDirectory = storage.storageDirectory.appending(path: "nostr_media")
        var continuation: AsyncStream<Event>.Continuation!
        self.eventsStream = AsyncStream { continuation = $0 }
        self.emit = continuation
    }

    /// Validates an attachment ID against the relay's safe character set (no path traversal).
    public static func isValidAttachmentID(_ id: String) -> Bool {
        MessagingPluginContext.isValidAttachmentID(id)
    }

    // MARK: - Lifecycle & Streaming

    /// Starts the live WebSocket stream from the last stored cursor (`Setting.nostrCursor`),
    /// reconnecting with exponential backoff on transient failures.
    public func startStream() {
        guard !closed, streamTask == nil else { return }
        streamTask = Task { [weak self] in
            var backoffSeconds: UInt64 = 1
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let cursor = (try? self.storage.nostrCursor()) ?? 0
                    let stream = try await self.client.openStream(after: cursor)
                    backoffSeconds = 1
                    for try await frame in stream {
                        try Task.checkCancellation()
                        await self.handleStreamFrame(frame)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    await self.emitError("Nostr stream disconnected: \(PeelError.readable(error))")
                }
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(backoffSeconds * 2, 30)
            }
        }
    }

    public func stopStream() {
        streamTask?.cancel()
        streamTask = nil
    }

    public func close() {
        closed = true
        stopStream()
        emit.finish()
    }

    private func emitError(_ message: String) {
        guard !closed else { return }
        emit.yield(.error(message))
    }

    // MARK: - Auth & Configuration

    @discardableResult
    public func signInWithKey(
        nsec: String? = nil,
        hex: String? = nil,
        mnemonic: String? = nil,
        generate: Bool = false
    ) async throws -> NostrKeyAuthResult {
        let result = try await client.authWithKey(nsec: nsec, hex: hex, mnemonic: mnemonic, generate: generate)
        _ = try? await refreshAuthStatus()
        return result
    }

    @discardableResult
    public func signInWithBunker(uri: String) async throws -> NostrBunkerAuthResult {
        let result = try await client.authWithBunker(uri: uri, startQr: false, relays: nil, name: nil)
        _ = try? await refreshAuthStatus()
        return result
    }

    public func startBunkerQR(relays: [String]? = nil, name: String = "Peel") async throws -> String {
        let result = try await client.authWithBunker(uri: nil, startQr: true, relays: relays, name: name)
        guard let uri = result.nostrConnectUri, !uri.isEmpty else {
            throw PeelError("Nostr relay did not return a nostrconnect:// URI")
        }
        return uri
    }

    @discardableResult
    public func refreshAuthStatus() async throws -> NostrAuthStatus {
        let status = try await client.authStatus()
        authStatus = status
        emit.yield(.authStatus(status))
        return status
    }

    public func logout() async throws {
        stopStream()
        try await client.logout()
        try storage.setNostrCursor(0)
        authStatus = NostrAuthStatus(connected: false)
        emit.yield(.authStatus(authStatus))
    }

    @discardableResult
    public func updateConfig(relays: [String]? = nil, blossomServers: [String]? = nil) async throws -> NostrConfigResult {
        let result = try await client.updateConfig(relays: relays, blossomServers: blossomServers)
        authStatus.relays = result.relays
        authStatus.blossomServers = result.blossomServers
        emit.yield(.authStatus(authStatus))
        return result
    }

    // MARK: - Sync & Catch-up

    /// Fetches Nostr contacts (kind 3 + DM peers with kind 0 profile metadata),
    /// NIP-17 private group DMs, and joined NIP-29 relay groups from the relay and
    /// upserts them into `contact` with `transport = 'nostr'`, `ready = 1`.
    @discardableResult
    public func syncChats() async throws -> [NostrChatSummary] {
        let chats = try await client.listChats()
        for chat in chats {
            guard NostrChatID.isNostr(chat.chatId) else { continue }
            try storage.upsertNostrContact(
                chatId: chat.chatId,
                name: chat.resolvedName,
                photoURL: chat.picture,
                addedAt: chat.joinedAt ?? chat.updatedAt
            )
        }
        return chats
    }

    /// Catches up all relay events after `Setting.nostrCursor` in pages until `hasMore == false`.
    /// Returns the number of events processed.
    @discardableResult
    public func catchUp(limit: Int = 200) async throws -> Int {
        var cursor = try storage.nostrCursor()
        var processed = 0
        while true {
            let page = try await client.fetchEvents(after: cursor, limit: limit)
            for event in page.events {
                try ingest(event)
                processed += 1
            }
            if page.nextSeq > cursor {
                cursor = page.nextSeq
                try storage.setNostrCursor(cursor)
            }
            if !page.hasMore || page.events.isEmpty { break }
        }
        return processed
    }

    // MARK: - NIP-29 Relay Groups

    public func listNip29Groups(relay: String) async throws -> [NostrNip29Group] {
        try await client.listNip29Groups(relay: relay).groups
    }

    @discardableResult
    public func joinNip29Group(
        relay: String,
        groupId: String,
        inviteCode: String? = nil,
        name: String? = nil
    ) async throws -> NostrNip29Group {
        let result = try await client.joinNip29Group(relay: relay, groupId: groupId, inviteCode: inviteCode, name: name)
        try storage.upsertNostrContact(
            chatId: result.chatId,
            name: result.group.name,
            photoURL: result.group.picture,
            addedAt: result.group.joinedAt ?? Date.now.millisecondsSince1970
        )
        return result.group
    }

    public func leaveNip29Group(chatId: String) async throws {
        guard NostrChatID.isNip29(chatId) else {
            throw PeelError("invalid NIP-29 group chat ID")
        }
        _ = try await client.leaveNip29Group(chatId: chatId)
    }

    // MARK: - Sending & Actions

    @discardableResult
    public func sendText(
        _ text: String,
        in chatId: String,
        replyTo: String? = nil,
        customEmojis: [NostrCustomEmoji] = [],
        legacyNip04Fallback: Bool = false
    ) async throws -> Message {
        guard NostrChatID.isNostr(chatId) else { throw PeelError("invalid Nostr chat ID") }
        let result = try await client.sendMessage(
            chatId: chatId,
            participants: nil,
            subject: nil,
            text: text,
            replyTo: replyTo,
            attachments: [],
            customEmojis: customEmojis,
            legacyNip04Fallback: legacyNip04Fallback
        )
        let event = NostrEvent(
            seq: result.seq,
            type: "message",
            protocol: result.protocol,
            chatId: result.chatId,
            nostrEventId: result.eventId,
            senderPubkey: authStatus.pubkey,
            fromMe: true,
            timestamp: Date.now.millisecondsSince1970,
            text: text,
            replyTo: replyTo,
            customEmojis: customEmojis.isEmpty ? nil : customEmojis
        )
        return try ingestMessage(event)
    }

    @discardableResult
    public func sendAttachment(
        data: Data,
        mimeType: String,
        filename: String?,
        caption: String? = nil,
        in chatId: String,
        replyTo: String? = nil
    ) async throws -> Message {
        guard NostrChatID.isNostr(chatId) else { throw PeelError("invalid Nostr chat ID") }
        let uploaded = try await client.uploadAttachment(data: data, mimeType: mimeType, filename: filename)
        let localURL = try cacheAttachmentData(data, id: uploaded.id)
        let result = try await client.sendMessage(
            chatId: chatId,
            participants: nil,
            subject: nil,
            text: caption,
            replyTo: replyTo,
            attachments: [uploaded.id],
            customEmojis: [],
            legacyNip04Fallback: false
        )
        let ref = SignalAttachmentRef(
            id: uploaded.id,
            url: uploaded.url,
            mimeType: uploaded.mimeType,
            filename: uploaded.filename ?? filename,
            size: uploaded.size,
            sha256: uploaded.sha256,
            localPath: localURL.path
        )
        let event = NostrEvent(
            seq: result.seq,
            type: "message",
            protocol: result.protocol,
            chatId: result.chatId,
            nostrEventId: result.eventId,
            senderPubkey: authStatus.pubkey,
            fromMe: true,
            timestamp: Date.now.millisecondsSince1970,
            text: caption,
            replyTo: replyTo,
            attachments: [ref]
        )
        return try ingestMessage(event, localPath: localURL.path)
    }

    public func sendReaction(
        emoji: String,
        targetEventId: String,
        targetPubkey: String? = nil,
        in chatId: String
    ) async throws {
        guard NostrChatID.isNostr(chatId) else { throw PeelError("invalid Nostr chat ID") }
        let result = try await client.sendReaction(
            chatId: chatId,
            targetEventId: targetEventId,
            emoji: emoji,
            targetPubkey: targetPubkey
        )
        let event = NostrEvent(
            seq: result.seq,
            type: "reaction",
            chatId: chatId,
            nostrEventId: result.eventId,
            senderPubkey: authStatus.pubkey,
            fromMe: true,
            timestamp: Date.now.millisecondsSince1970,
            targetEventId: targetEventId,
            emoji: emoji
        )
        try ingest(event)
    }

    @discardableResult
    public func deleteMessage(targetEventId: String, in chatId: String) async throws -> Message? {
        guard NostrChatID.isNostr(chatId) else { throw PeelError("invalid Nostr chat ID") }
        let result = try await client.deleteMessage(chatId: chatId, targetEventId: targetEventId)
        let event = NostrEvent(
            seq: result.seq,
            type: "delete",
            chatId: chatId,
            nostrEventId: result.eventId,
            senderPubkey: authStatus.pubkey,
            fromMe: true,
            timestamp: Date.now.millisecondsSince1970,
            targetEventId: targetEventId
        )
        try ingest(event)
        return try storage.nostrMessage(in: chatId, nostrEventId: targetEventId)
    }

    /// Marks `chatId` read locally (`transport = 'nostr'`).
    public func markRead(chatId: String) throws {
        try storage.markNostrChatRead(chatId: chatId)
    }

    /// Downloads an attachment from the relay (decrypted from local cache or Blossom),
    /// caches it locally under `nostr_media/`, and updates `message.signalLocalPath` if
    /// `messageID` is provided.
    @discardableResult
    public func downloadAttachment(id: String, forMessageID messageID: Int64? = nil) async throws -> URL {
        guard Self.isValidAttachmentID(id) else {
            throw PeelError("invalid Nostr attachment ID")
        }
        let targetURL = mediaDirectory.appending(path: id)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            if let messageID {
                try storage.setNostrAttachmentLocalPath(messageID: messageID, attachmentID: id, localPath: targetURL.path)
            }
            return targetURL
        }
        let downloaded = try await client.downloadAttachment(id: id)
        let saved = try cacheAttachmentData(downloaded.data, id: id)
        if let messageID {
            try storage.setNostrAttachmentLocalPath(messageID: messageID, attachmentID: id, localPath: saved.path)
        }
        return saved
    }

    // MARK: - Event Ingestion

    private func handleStreamFrame(_ frame: NostrStreamFrame) {
        switch frame {
        case .event(let event):
            do {
                try ingest(event)
            } catch {
                emitError("Failed to store Nostr event #\(event.seq): \(PeelError.readable(error))")
            }
        case .status(let status):
            authStatus = status
            emit.yield(.authStatus(status))
        }
    }

    /// Processes one canonical `NostrEvent` idempotently into `Storage` and advances `Setting.nostrCursor`.
    public func ingest(_ event: NostrEvent) throws {
        switch event.type {
        case "message":
            _ = try ingestMessage(event)
        case "reaction":
            if let target = event.targetEventId, !target.isEmpty,
               let emoji = event.emoji, !emoji.isEmpty {
                let sender = event.senderPubkey ?? (event.fromMe ? "me" : "unknown")
                if let reactions = try storage.applyNostrReaction(
                    chatId: event.chatId,
                    targetEventId: target,
                    emoji: emoji,
                    sender: sender,
                    timestamp: event.timestamp
                ) {
                    emit.yield(.reaction(chatId: event.chatId, targetEventId: target, reactions: reactions))
                }
            }
        case "delete":
            if let target = event.targetEventId, !target.isEmpty {
                if let deleted = try storage.applyNostrDelete(chatId: event.chatId, targetEventId: target) {
                    emit.yield(.deleted(deleted))
                }
            }
        default:
            break
        }
        let current = try storage.nostrCursor()
        if event.seq > current {
            try storage.setNostrCursor(event.seq)
        }
    }

    @discardableResult
    private func ingestMessage(_ event: NostrEvent, localPath: String? = nil) throws -> Message {
        let stored = try storage.storeNostrMessage(
            seq: event.seq,
            chatId: event.chatId,
            nostrEventId: event.nostrEventId,
            senderPubkey: event.senderPubkey,
            fromMe: event.fromMe,
            timestamp: event.timestamp,
            text: event.text,
            replyToEventId: event.replyTo,
            attachments: event.attachments ?? [],
            customEmojis: event.customEmojis ?? [],
            localPath: localPath
        )
        let current = try storage.nostrCursor()
        if event.seq > current {
            try storage.setNostrCursor(event.seq)
        }
        emit.yield(.message(stored))
        return stored
    }

    private func cacheAttachmentData(_ data: Data, id: String) throws -> URL {
        guard Self.isValidAttachmentID(id) else {
            throw PeelError("invalid Nostr attachment ID")
        }
        try FileManager.default.createDirectory(
            at: mediaDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let dest = mediaDirectory.appending(path: id)
        try data.write(to: dest, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        return dest
    }
}
