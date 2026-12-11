import Foundation

/// Connection details for a Peel Signal relay: either the Mac local `SignalSidecar`
/// (`http://127.0.0.1:<port>`) or Peel Home's `/signal/*` peer port (`https://<host>:<port>`).
/// Never exposes its Bearer token in descriptions or mirrors.
public struct SignalRelayEndpoint: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let baseURL: URL
    public let token: String

    /// Returns nil unless `baseURL` is `https://` or an exact loopback `http://` address
    /// (`127.0.0.1`, `localhost`, `::1`) and `token` is non-empty.
    public init?(baseURL: URL, token: String) {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty, Self.isAllowedURL(baseURL) else { return nil }
        self.baseURL = baseURL
        self.token = trimmedToken
    }

    public var isLoopback: Bool {
        guard let host = baseURL.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    public static func isAllowedURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        if scheme == "http" {
            return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        }
        return false
    }

    public var description: String { baseURL.absoluteString }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["baseURL": baseURL], displayStyle: .struct) }
}

// MARK: - Relay Wire DTOs (plan.md Contracts §3 & Item 1 relay.mjs)

public struct SignalLinkStart: Codable, Sendable, Equatable {
    public var deviceLinkUri: String

    public init(deviceLinkUri: String) {
        self.deviceLinkUri = deviceLinkUri
    }
}

public struct SignalLinkStatus: Codable, Sendable, Equatable {
    public var linked: Bool
    public var account: String?
    public var aci: String?
    public var error: String?

    public init(linked: Bool, account: String? = nil, aci: String? = nil, error: String? = nil) {
        self.linked = linked
        self.account = account
        self.aci = aci
        self.error = error
    }
}

public struct SignalChatSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var kind: String
    public var name: String
    public var number: String?
    public var aci: String?
    public var blocked: Bool?
    public var groupId: String?
    public var description: String?
    public var isMember: Bool?
    public var members: [String]?

    public var isGroup: Bool { kind == "group" || SignalChatID.isGroup(id) }

    public init(
        id: String,
        kind: String,
        name: String,
        number: String? = nil,
        aci: String? = nil,
        blocked: Bool? = nil,
        groupId: String? = nil,
        description: String? = nil,
        isMember: Bool? = nil,
        members: [String]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.number = number
        self.aci = aci
        self.blocked = blocked
        self.groupId = groupId
        self.description = description
        self.isMember = isMember
        self.members = members
    }
}

public struct SignalQuote: Codable, Sendable, Equatable, Hashable {
    public var id: Int64?
    public var author: String?
    public var text: String?

    public init(id: Int64?, author: String? = nil, text: String? = nil) {
        self.id = id
        self.author = author
        self.text = text
    }
}

/// Canonical event record emitted by `signal-relay` (`events.ndjson`, `GET /signal/events`,
/// and `WSS /signal/stream`).
public struct SignalEvent: Codable, Sendable, Equatable {
    public var seq: Int64
    public var receivedAt: Int64?
    public var kind: String
    public var account: String?
    public var chatId: String
    public var sender: String?
    public var fromMe: Bool
    public var timestamp: Int64
    public var text: String?
    public var quote: SignalQuote?
    public var attachments: [SignalAttachmentRef]?
    public var sticker: SignalSticker?
    public var expiresInSeconds: Int?
    public var emoji: String?
    public var targetAuthor: String?
    public var targetTimestamp: Int64?
    public var isRemove: Bool?
    public var receiptType: String?
    public var timestamps: [Int64]?
    public var action: String?

    public init(
        seq: Int64,
        receivedAt: Int64? = nil,
        kind: String,
        account: String? = nil,
        chatId: String,
        sender: String? = nil,
        fromMe: Bool = false,
        timestamp: Int64,
        text: String? = nil,
        quote: SignalQuote? = nil,
        attachments: [SignalAttachmentRef]? = nil,
        sticker: SignalSticker? = nil,
        expiresInSeconds: Int? = nil,
        emoji: String? = nil,
        targetAuthor: String? = nil,
        targetTimestamp: Int64? = nil,
        isRemove: Bool? = nil,
        receiptType: String? = nil,
        timestamps: [Int64]? = nil,
        action: String? = nil
    ) {
        self.seq = seq
        self.receivedAt = receivedAt
        self.kind = kind
        self.account = account
        self.chatId = chatId
        self.sender = sender
        self.fromMe = fromMe
        self.timestamp = timestamp
        self.text = text
        self.quote = quote
        self.attachments = attachments
        self.sticker = sticker
        self.expiresInSeconds = expiresInSeconds
        self.emoji = emoji
        self.targetAuthor = targetAuthor
        self.targetTimestamp = targetTimestamp
        self.isRemove = isRemove
        self.receiptType = receiptType
        self.timestamps = timestamps
        self.action = action
    }
}

public struct SignalEventsPage: Codable, Sendable, Equatable {
    public var events: [SignalEvent]
    public var nextSeq: Int64
    public var hasMore: Bool

    public init(events: [SignalEvent], nextSeq: Int64, hasMore: Bool) {
        self.events = events
        self.nextSeq = nextSeq
        self.hasMore = hasMore
    }
}

public struct SignalActionResult: Codable, Sendable, Equatable {
    public var timestamp: Int64
    public var seq: Int64
    public var event: SignalEvent

    public init(timestamp: Int64, seq: Int64, event: SignalEvent) {
        self.timestamp = timestamp
        self.seq = seq
        self.event = event
    }
}

public struct SignalUploadedAttachment: Codable, Sendable, Equatable {
    public var id: String
    public var mimeType: String
    public var filename: String?
    public var size: Int64
    public var sha256: String

    public init(id: String, mimeType: String, filename: String? = nil, size: Int64, sha256: String) {
        self.id = id
        self.mimeType = mimeType
        self.filename = filename
        self.size = size
        self.sha256 = sha256
    }
}

/// A frame pushed by `WSS /signal/stream`.
public enum SignalStreamFrame: Sendable, Equatable {
    case event(SignalEvent)
    case ready(lastSeq: Int64, linked: Bool)
    case linkStatus(SignalLinkStatus)

    private struct Envelope: Decodable {
        var type: String
        var event: SignalEvent?
        var lastSeq: Int64?
        var linked: Bool?
        var status: SignalLinkStatus?
    }

    public static func decode(from data: Data) throws -> SignalStreamFrame? {
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        switch env.type {
        case "event":
            guard let event = env.event else { return nil }
            return .event(event)
        case "ready":
            return .ready(lastSeq: env.lastSeq ?? 0, linked: env.linked ?? false)
        case "link_status":
            guard let status = env.status else { return nil }
            return .linkStatus(status)
        default:
            return nil
        }
    }
}

// MARK: - Transport Abstraction

/// Network interface to the Peel Signal relay (`/signal/*`), injected into `SignalEngine`
/// so unit tests can drive the engine with an in-memory mock without launching Node or network.
public protocol SignalRelayTransport: Sendable {
    func startLink(deviceName: String?) async throws -> SignalLinkStart
    func linkStatus() async throws -> SignalLinkStatus
    func unlink() async throws
    func listChats() async throws -> [SignalChatSummary]
    func fetchEvents(after seq: Int64, limit: Int) async throws -> SignalEventsPage
    func sendMessage(
        chatId: String,
        text: String?,
        quote: SignalQuote?,
        attachments: [String],
        sticker: SignalSticker?
    ) async throws -> SignalActionResult
    func sendReaction(
        chatId: String,
        emoji: String,
        targetAuthor: String,
        targetTimestamp: Int64,
        remove: Bool
    ) async throws -> SignalActionResult
    func editMessage(chatId: String, targetTimestamp: Int64, text: String) async throws -> SignalActionResult
    func deleteMessage(chatId: String, targetTimestamp: Int64) async throws -> SignalActionResult
    func sendReceipt(chatId: String, type: String, targetTimestamps: [Int64], stop: Bool) async throws
    func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> SignalUploadedAttachment
    func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?)
    func openStream(after seq: Int64) async throws -> AsyncThrowingStream<SignalStreamFrame, any Error>
}

// MARK: - Default HTTP + WebSocket Relay Client

/// Concrete `SignalRelayTransport` speaking to `signal-relay` over HTTP/TLS + WebSocket.
/// Uses an ephemeral `Web.session` with no cookies, no URL cache, and no redirects.
public final class HTTPSignalRelayClient: SignalRelayTransport, Sendable {
    public let endpoint: SignalRelayEndpoint
    private let session: URLSession

    public init(endpoint: SignalRelayEndpoint) {
        self.endpoint = endpoint
        self.session = Web.session(
            requestTimeout: 30,
            resourceTimeout: 120,
            direct: endpoint.isLoopback
        ) { _, _ in nil }
    }

    private func url(path: String, query: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) else {
            throw PeelError("invalid Signal relay URL")
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + path
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw PeelError("could not build Signal relay URL for \(path)") }
        return url
    }

    private func request(method: String, path: String, query: [URLQueryItem] = [], body: Data? = nil, contentType: String? = "application/json") throws -> URLRequest {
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
            throw PeelError("Signal relay returned a non-HTTP response")
        }
        guard statuses.contains(http.statusCode) else {
            throw PeelError("Signal relay refused \(req.url?.path ?? "request") (HTTP \(http.statusCode))")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func performEmpty(_ req: URLRequest, expecting statuses: Set<Int> = [200]) async throws {
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PeelError("Signal relay returned a non-HTTP response")
        }
        guard statuses.contains(http.statusCode) else {
            throw PeelError("Signal relay refused \(req.url?.path ?? "request") (HTTP \(http.statusCode))")
        }
    }

    public func startLink(deviceName: String?) async throws -> SignalLinkStart {
        struct Body: Encodable { var deviceName: String? }
        let body = try JSONEncoder().encode(Body(deviceName: deviceName))
        let req = try request(method: "POST", path: "/signal/link/start", body: body)
        return try await performJSON(req)
    }

    public func linkStatus() async throws -> SignalLinkStatus {
        let req = try request(method: "GET", path: "/signal/link/status", contentType: nil)
        return try await performJSON(req)
    }

    public func unlink() async throws {
        let req = try request(method: "POST", path: "/signal/unlink", body: Data("{}".utf8))
        try await performEmpty(req)
    }

    public func listChats() async throws -> [SignalChatSummary] {
        struct Response: Decodable { var chats: [SignalChatSummary] }
        let req = try request(method: "GET", path: "/signal/chats", contentType: nil)
        let response: Response = try await performJSON(req)
        return response.chats
    }

    public func fetchEvents(after seq: Int64, limit: Int) async throws -> SignalEventsPage {
        let req = try request(
            method: "GET",
            path: "/signal/events",
            query: [
                URLQueryItem(name: "after", value: String(max(seq, 0))),
                URLQueryItem(name: "limit", value: String(max(1, min(limit, 1000)))),
            ],
            contentType: nil
        )
        return try await performJSON(req)
    }

    public func sendMessage(
        chatId: String,
        text: String?,
        quote: SignalQuote?,
        attachments: [String],
        sticker: SignalSticker?
    ) async throws -> SignalActionResult {
        struct Body: Encodable {
            var chatId: String
            var text: String?
            var quote: SignalQuote?
            var attachments: [String]?
            var sticker: SignalSticker?
        }
        let body = try JSONEncoder().encode(Body(
            chatId: chatId,
            text: text,
            quote: quote,
            attachments: attachments.isEmpty ? nil : attachments,
            sticker: sticker
        ))
        let req = try request(method: "POST", path: "/signal/send", body: body)
        return try await performJSON(req)
    }

    public func sendReaction(
        chatId: String,
        emoji: String,
        targetAuthor: String,
        targetTimestamp: Int64,
        remove: Bool
    ) async throws -> SignalActionResult {
        struct Body: Encodable {
            var chatId: String
            var emoji: String
            var targetAuthor: String
            var targetTimestamp: Int64
            var remove: Bool
        }
        let body = try JSONEncoder().encode(Body(
            chatId: chatId,
            emoji: emoji,
            targetAuthor: targetAuthor,
            targetTimestamp: targetTimestamp,
            remove: remove
        ))
        let req = try request(method: "POST", path: "/signal/react", body: body)
        return try await performJSON(req)
    }

    public func editMessage(chatId: String, targetTimestamp: Int64, text: String) async throws -> SignalActionResult {
        struct Body: Encodable {
            var chatId: String
            var targetTimestamp: Int64
            var text: String
        }
        let body = try JSONEncoder().encode(Body(chatId: chatId, targetTimestamp: targetTimestamp, text: text))
        let req = try request(method: "POST", path: "/signal/edit", body: body)
        return try await performJSON(req)
    }

    public func deleteMessage(chatId: String, targetTimestamp: Int64) async throws -> SignalActionResult {
        struct Body: Encodable {
            var chatId: String
            var targetTimestamp: Int64
        }
        let body = try JSONEncoder().encode(Body(chatId: chatId, targetTimestamp: targetTimestamp))
        let req = try request(method: "POST", path: "/signal/delete", body: body)
        return try await performJSON(req)
    }

    public func sendReceipt(chatId: String, type: String, targetTimestamps: [Int64], stop: Bool) async throws {
        struct Body: Encodable {
            var chatId: String
            var type: String
            var targetTimestamps: [Int64]?
            var stop: Bool?
        }
        let body = try JSONEncoder().encode(Body(
            chatId: chatId,
            type: type,
            targetTimestamps: targetTimestamps.isEmpty ? nil : targetTimestamps,
            stop: type == "typing" ? stop : nil
        ))
        let req = try request(method: "POST", path: "/signal/receipt", body: body)
        try await performEmpty(req)
    }

    public func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> SignalUploadedAttachment {
        var req = try request(method: "POST", path: "/signal/attachments", body: data, contentType: mimeType)
        if let filename, !filename.isEmpty {
            let safe = filename.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            req.setValue(safe, forHTTPHeaderField: "X-Filename")
        }
        return try await performJSON(req, expecting: [200, 201])
    }

    public func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
        guard SignalEngine.isValidAttachmentID(id) else {
            throw PeelError("invalid Signal attachment ID")
        }
        let req = try request(method: "GET", path: "/signal/attachments/\(id)", contentType: nil)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PeelError("Signal relay returned a non-HTTP response")
        }
        guard http.statusCode == 200 else {
            throw PeelError("Signal relay refused attachment download (HTTP \(http.statusCode))")
        }
        let mimeType = http.value(forHTTPHeaderField: "Content-Type")
        let disposition = http.value(forHTTPHeaderField: "Content-Disposition")
        let filename = Self.parseFilename(fromContentDisposition: disposition)
        return (data, mimeType, filename)
    }

    public func openStream(after seq: Int64) async throws -> AsyncThrowingStream<SignalStreamFrame, any Error> {
        var httpURL = try url(
            path: "/signal/stream",
            query: [URLQueryItem(name: "after", value: String(max(seq, 0)))]
        )
        guard var components = URLComponents(url: httpURL, resolvingAgainstBaseURL: false) else {
            throw PeelError("invalid Signal WebSocket URL")
        }
        components.scheme = (components.scheme?.lowercased() == "https") ? "wss" : "ws"
        guard let wsURL = components.url else { throw PeelError("invalid Signal WebSocket URL") }
        httpURL = wsURL

        var req = URLRequest(url: httpURL)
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
                        if let frame = try SignalStreamFrame.decode(from: data) {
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

// MARK: - SignalEngine Actor

/// Manages Signal linked-device sync, live WebSocket streaming, and all-format
/// messaging against a Peel Signal relay (Mac local `SignalSidecar` or Peel Home),
/// persisting contacts and messages into `Storage` under `transport = "signal"`.
///
/// Strictly isolated from Sphinx `Engine` and `sphinxrs`.
public actor SignalEngine {
    public enum Event: Sendable, Equatable {
        case linkStatus(SignalLinkStatus)
        case message(Message)
        case reaction(chatId: String, targetTimestamp: Int64, reactions: [SignalReaction])
        case edited(Message)
        case deleted(Message)
        case receipt(chatId: String, sender: String?, receiptType: String, timestamps: [Int64])
        case typing(chatId: String, sender: String?, active: Bool)
        case error(String)
    }

    public let storage: Storage
    private let client: any SignalRelayTransport
    private let mediaDirectory: URL
    private var streamTask: Task<Void, Never>?
    private var closed = false
    private let eventsStream: AsyncStream<Event>
    private let emit: AsyncStream<Event>.Continuation

    public private(set) var linkStatus: SignalLinkStatus = SignalLinkStatus(linked: false)

    public var events: AsyncStream<Event> { eventsStream }

    public init(storage: Storage, endpoint: SignalRelayEndpoint) {
        self.init(storage: storage, client: HTTPSignalRelayClient(endpoint: endpoint))
    }

    public init(storage: Storage, client: any SignalRelayTransport) {
        self.storage = storage
        self.client = client
        self.mediaDirectory = storage.directory.appending(path: "signal_media")
        var continuation: AsyncStream<Event>.Continuation!
        self.eventsStream = AsyncStream { continuation = $0 }
        self.emit = continuation
    }

    /// Validates an attachment ID against the relay's safe character set (no path traversal).
    public static func isValidAttachmentID(_ id: String) -> Bool {
        guard (8...128).contains(id.count) else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v) || v == 95 || v == 45
        }
    }

    // MARK: - Lifecycle & Streaming

    /// Starts the live WebSocket stream from the last stored cursor (`Setting.signalCursor`),
    /// reconnecting with exponential backoff on transient failures.
    public func startStream() {
        guard !closed, streamTask == nil else { return }
        streamTask = Task { [weak self] in
            var backoffSeconds: UInt64 = 1
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let cursor = (try? self.storage.signalCursor()) ?? 0
                    let stream = try await self.client.openStream(after: cursor)
                    backoffSeconds = 1
                    for try await frame in stream {
                        try Task.checkCancellation()
                        await self.handleStreamFrame(frame)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    await self.emitError("Signal stream disconnected: \(PeelError.readable(error))")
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

    // MARK: - Provisioning

    public func startLink(deviceName: String = "Peel") async throws -> String {
        let result = try await client.startLink(deviceName: deviceName)
        return result.deviceLinkUri
    }

    @discardableResult
    public func refreshLinkStatus() async throws -> SignalLinkStatus {
        let status = try await client.linkStatus()
        linkStatus = status
        emit.yield(.linkStatus(status))
        return status
    }

    public func unlink() async throws {
        stopStream()
        try await client.unlink()
        try storage.setSignalCursor(0)
        linkStatus = SignalLinkStatus(linked: false)
        emit.yield(.linkStatus(linkStatus))
    }

    // MARK: - Sync & Catch-up

    /// Fetches Signal contacts and groups from the relay and upserts them into `contact`
    /// with `transport = 'signal'`, `ready = 1`.
    @discardableResult
    public func syncChats() async throws -> [SignalChatSummary] {
        let chats = try await client.listChats()
        for chat in chats {
            guard SignalChatID.isSignal(chat.id) else { continue }
            try storage.upsertSignalContact(chatId: chat.id, name: chat.name)
        }
        return chats
    }

    /// Catches up all relay events after `Setting.signalCursor` in pages until `hasMore == false`.
    /// Returns the number of events processed.
    @discardableResult
    public func catchUp(limit: Int = 200) async throws -> Int {
        var cursor = try storage.signalCursor()
        var processed = 0
        while true {
            let page = try await client.fetchEvents(after: cursor, limit: limit)
            for event in page.events {
                try ingest(event)
                processed += 1
            }
            if page.nextSeq > cursor {
                cursor = page.nextSeq
                try storage.setSignalCursor(cursor)
            }
            if !page.hasMore || page.events.isEmpty { break }
        }
        return processed
    }

    // MARK: - Sending & Actions

    @discardableResult
    public func sendText(_ text: String, in chatId: String, quote: SignalQuote? = nil) async throws -> Message {
        guard SignalChatID.isSignal(chatId) else { throw PeelError("invalid Signal chat ID") }
        let result = try await client.sendMessage(
            chatId: chatId,
            text: text,
            quote: quote,
            attachments: [],
            sticker: nil
        )
        return try ingestMessage(result.event)
    }

    @discardableResult
    public func sendAttachment(
        data: Data,
        mimeType: String,
        filename: String?,
        caption: String? = nil,
        in chatId: String,
        quote: SignalQuote? = nil
    ) async throws -> Message {
        guard SignalChatID.isSignal(chatId) else { throw PeelError("invalid Signal chat ID") }
        let uploaded = try await client.uploadAttachment(data: data, mimeType: mimeType, filename: filename)
        let localURL = try cacheAttachmentData(data, id: uploaded.id)
        let result = try await client.sendMessage(
            chatId: chatId,
            text: caption,
            quote: quote,
            attachments: [uploaded.id],
            sticker: nil
        )
        return try ingestMessage(result.event, localPath: localURL.path)
    }

    @discardableResult
    public func sendSticker(_ sticker: SignalSticker, in chatId: String) async throws -> Message {
        guard SignalChatID.isSignal(chatId) else { throw PeelError("invalid Signal chat ID") }
        let result = try await client.sendMessage(
            chatId: chatId,
            text: nil,
            quote: nil,
            attachments: [],
            sticker: sticker
        )
        return try ingestMessage(result.event)
    }

    public func sendReaction(
        emoji: String,
        targetAuthor: String,
        targetTimestamp: Int64,
        remove: Bool = false,
        in chatId: String
    ) async throws {
        guard SignalChatID.isSignal(chatId) else { throw PeelError("invalid Signal chat ID") }
        let result = try await client.sendReaction(
            chatId: chatId,
            emoji: emoji,
            targetAuthor: targetAuthor,
            targetTimestamp: targetTimestamp,
            remove: remove
        )
        try ingest(result.event)
    }

    @discardableResult
    public func editMessage(targetTimestamp: Int64, text: String, in chatId: String) async throws -> Message? {
        guard SignalChatID.isSignal(chatId) else { throw PeelError("invalid Signal chat ID") }
        let result = try await client.editMessage(chatId: chatId, targetTimestamp: targetTimestamp, text: text)
        try ingest(result.event)
        return try storage.latestMessage(in: chatId, signalTimestamp: targetTimestamp)
    }

    @discardableResult
    public func deleteMessage(targetTimestamp: Int64, in chatId: String) async throws -> Message? {
        guard SignalChatID.isSignal(chatId) else { throw PeelError("invalid Signal chat ID") }
        let result = try await client.deleteMessage(chatId: chatId, targetTimestamp: targetTimestamp)
        try ingest(result.event)
        return try storage.latestMessage(in: chatId, signalTimestamp: targetTimestamp)
    }

    public func sendReadReceipt(in chatId: String, timestamps: [Int64]) async throws {
        guard SignalChatID.isSignal(chatId), !timestamps.isEmpty else { return }
        try await client.sendReceipt(chatId: chatId, type: "read", targetTimestamps: timestamps, stop: false)
    }

    public func sendTyping(in chatId: String, stop: Bool = false) async throws {
        guard SignalChatID.isSignal(chatId) else { return }
        try await client.sendReceipt(chatId: chatId, type: "typing", targetTimestamps: [], stop: stop)
    }

    /// Marks `chatId` read locally (`transport = 'signal'`) and sends Signal read receipts
    /// for any newly read incoming messages.
    public func markRead(chatId: String) async throws {
        let newlyRead = try storage.markSignalChatRead(chatId: chatId)
        if !newlyRead.isEmpty {
            try await sendReadReceipt(in: chatId, timestamps: newlyRead)
        }
    }

    /// Downloads an attachment from the relay, caches it locally under `signal_media/`,
    /// and updates `message.signalLocalPath` if `messageID` is provided.
    @discardableResult
    public func downloadAttachment(id: String, forMessageID messageID: Int64? = nil) async throws -> URL {
        guard Self.isValidAttachmentID(id) else {
            throw PeelError("invalid Signal attachment ID")
        }
        let targetURL = mediaDirectory.appending(path: id)
        if FileManager.default.fileExists(atPath: targetURL.path) {
            if let messageID {
                try storage.setSignalAttachmentLocalPath(messageID: messageID, attachmentID: id, localPath: targetURL.path)
            }
            return targetURL
        }
        let downloaded = try await client.downloadAttachment(id: id)
        let saved = try cacheAttachmentData(downloaded.data, id: id)
        if let messageID {
            try storage.setSignalAttachmentLocalPath(messageID: messageID, attachmentID: id, localPath: saved.path)
        }
        return saved
    }

    // MARK: - Event Ingestion

    private func handleStreamFrame(_ frame: SignalStreamFrame) {
        switch frame {
        case .event(let event):
            do {
                try ingest(event)
            } catch {
                emitError("Failed to store Signal event #\(event.seq): \(PeelError.readable(error))")
            }
        case .ready(let lastSeq, let linked):
            linkStatus.linked = linked
            if let current = try? storage.signalCursor(), lastSeq > current {
                try? storage.setSignalCursor(lastSeq)
            }
            emit.yield(.linkStatus(linkStatus))
        case .linkStatus(let status):
            linkStatus = status
            emit.yield(.linkStatus(status))
        }
    }

    /// Processes one canonical `SignalEvent` idempotently into `Storage` and advances `Setting.signalCursor`.
    public func ingest(_ event: SignalEvent) throws {
        switch event.kind {
        case "message":
            _ = try ingestMessage(event)
        case "reaction":
            if let target = event.targetTimestamp, let emoji = event.emoji, !emoji.isEmpty {
                let sender = event.sender ?? (event.fromMe ? "me" : "unknown")
                if let reactions = try storage.applySignalReaction(
                    chatId: event.chatId,
                    targetTimestamp: target,
                    emoji: emoji,
                    sender: sender,
                    timestamp: event.timestamp,
                    isRemove: event.isRemove ?? false
                ) {
                    emit.yield(.reaction(chatId: event.chatId, targetTimestamp: target, reactions: reactions))
                }
            }
        case "edit":
            if let target = event.targetTimestamp, let text = event.text {
                if let updated = try storage.applySignalEdit(
                    chatId: event.chatId,
                    targetTimestamp: target,
                    text: text,
                    editedAt: event.timestamp
                ) {
                    emit.yield(.edited(updated))
                }
            }
        case "delete":
            if let target = event.targetTimestamp {
                if let deleted = try storage.applySignalDelete(chatId: event.chatId, targetTimestamp: target) {
                    emit.yield(.deleted(deleted))
                }
            }
        case "receipt":
            emit.yield(.receipt(
                chatId: event.chatId,
                sender: event.sender,
                receiptType: event.receiptType ?? "delivery",
                timestamps: event.timestamps ?? []
            ))
        case "typing":
            emit.yield(.typing(
                chatId: event.chatId,
                sender: event.sender,
                active: event.action != "stopped"
            ))
        default:
            break
        }
        let current = try storage.signalCursor()
        if event.seq > current {
            try storage.setSignalCursor(event.seq)
        }
    }

    @discardableResult
    private func ingestMessage(_ event: SignalEvent, localPath: String? = nil) throws -> Message {
        let stored = try storage.storeSignalMessage(
            seq: event.seq,
            chatId: event.chatId,
            sender: event.sender,
            fromMe: event.fromMe,
            timestamp: event.timestamp,
            text: event.text,
            quoteTimestamp: event.quote?.id,
            attachments: event.attachments ?? [],
            sticker: event.sticker,
            localPath: localPath
        )
        let current = try storage.signalCursor()
        if event.seq > current {
            try storage.setSignalCursor(event.seq)
        }
        emit.yield(.message(stored))
        return stored
    }

    private func cacheAttachmentData(_ data: Data, id: String) throws -> URL {
        guard Self.isValidAttachmentID(id) else {
            throw PeelError("invalid Signal attachment ID")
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

private extension Storage {
    func latestMessage(in chatId: String, signalTimestamp: Int64) throws -> Message? {
        try pool.read { db in
            try Message.fetchOne(
                db,
                sql: "SELECT * FROM message WHERE chat = ? AND transport = 'signal' AND signalTimestamp = ? LIMIT 1",
                arguments: [chatId, signalTimestamp]
            )
        }
    }
}
