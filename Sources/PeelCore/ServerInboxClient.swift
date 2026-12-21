import Foundation

// Push & catch-up client for Stadeum server alerts (`GET /rooms` WebSocket +
// `GET /inbox/changes?cursor=<seq>`). Per linked `BoxLink`, writes every raw
// event to the active `ServerEventStore` (the user's personal Strut graph as a
// `StrutMessage` node, or live in-memory fallback when no personal Strut is
// connected) before firing any downstream filtering callback, persists
// per-origin catch-up cursors in device-local preferences, and updates the
// existing `StrutMessage` node directly on user interactions.

/// Transport-level failures for inbox HTTP and WebSocket calls.
public enum ServerInboxError: Error, Sendable, Equatable {
    /// HTTP 401: the `peer:person` token was refused; caller should renew once.
    case unauthorized
    /// HTTP 403: the member is no longer linked or the credential lacks actor scope.
    case forbidden(String?)
    /// Any other unexpected HTTP status.
    case httpStatus(Int, String?)
    /// Unreadable response payload.
    case invalidPayload
}

/// Pure parsers for `GET /rooms` frames and `GET /inbox/changes` bodies that
/// preserve each envelope's raw JSON object verbatim for `StrutMessage.meta.rawEnvelope`.
public enum ServerInboxParser {
    /// Parses a `GET /rooms` WebSocket frame. Returns `(envelope, rawJSON)` for
    /// `{ "event": "inbox.message", "message": { ... } }`, or `nil` for other
    /// room frames (such as `run.end` or `job.update`).
    public static func parseRoomFrame(_ data: Data) throws -> (envelope: InboxEnvelope, rawJSON: String)? {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard (root["event"] as? String) == "inbox.message",
              let messageObject = root["message"] as? [String: Any] else {
            return nil
        }
        let rawData = try JSONSerialization.data(
            withJSONObject: messageObject,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        let envelope = try JSONDecoder().decode(InboxEnvelope.self, from: rawData)
        let rawJSON = String(decoding: rawData, as: UTF8.self)
        return (envelope, rawJSON)
    }

    /// Parses a `GET /inbox/changes` response body into its cursor/flags and
    /// each message paired with its raw JSON string.
    public static func parseChangesResponse(
        _ data: Data
    ) throws -> (cursor: String, reset: Bool, more: Bool, items: [(envelope: InboxEnvelope, rawJSON: String)]) {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cursor = root["cursor"] as? String else {
            throw ServerInboxError.invalidPayload
        }
        let reset = (root["reset"] as? Bool) ?? false
        let more = (root["more"] as? Bool) ?? false
        let rawMessages = (root["messages"] as? [Any]) ?? []
        var items: [(envelope: InboxEnvelope, rawJSON: String)] = []
        items.reserveCapacity(rawMessages.count)
        let decoder = JSONDecoder()
        for entry in rawMessages {
            guard JSONSerialization.isValidJSONObject(entry) else { continue }
            let rawData = try JSONSerialization.data(
                withJSONObject: entry,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            let envelope = try decoder.decode(InboxEnvelope.self, from: rawData)
            let rawJSON = String(decoding: rawData, as: UTF8.self)
            items.append((envelope, rawJSON))
        }
        return (cursor, reset, more, items)
    }
}

/// Injectable network seam for `ServerInboxWatcher` (real implementation uses
/// `Web.requestStrut` and `Web.strutWebSocket`; tests supply an in-memory stub).
public protocol ServerInboxTransport: Sendable {
    func fetchChanges(box: BoxLink, cursor: String?, limit: Int) async throws -> Data
    func openRoom(box: BoxLink) async throws -> AsyncThrowingStream<Data, any Error>
    func fetchInbox(box: BoxLink, limit: Int) async throws -> Data
    func patchInboxMessage(box: BoxLink, id: String, patch: [String: JSONValue]) async throws
}

extension ServerInboxTransport {
    public func fetchInbox(box _: BoxLink, limit _: Int) async throws -> Data {
        Data(#"{"messages":[]}"#.utf8)
    }

    public func patchInboxMessage(box _: BoxLink, id _: String, patch _: [String: JSONValue]) async throws {}
}

/// Production `ServerInboxTransport` over `Web.requestStrut` and `URLSessionWebSocketTask`.
public struct URLSessionServerInboxTransport: ServerInboxTransport {
    /// Maximum response size for one `GET /inbox/changes` page (4 MB).
    private static let changesLimit = 4 * 1024 * 1024

    public init() {}

    public func fetchChanges(box: BoxLink, cursor: String?, limit: Int) async throws -> Data {
        var components = URLComponents(url: box.url.appending(path: "inbox/changes"), resolvingAgainstBaseURL: true)
        var queryItems: [URLQueryItem] = [URLQueryItem(name: "limit", value: String(max(1, min(limit, 200))))]
        if let cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { throw ServerInboxError.invalidPayload }
        let (status, data) = try await Web.requestStrut(
            "GET",
            url,
            bearer: box.token,
            limit: Self.changesLimit,
            what: "inbox changes"
        )
        switch status {
        case 200:
            return data
        case 401:
            throw ServerInboxError.unauthorized
        case 403:
            throw ServerInboxError.forbidden(Self.errorMessage(from: data))
        default:
            throw ServerInboxError.httpStatus(status, Self.errorMessage(from: data))
        }
    }

    public func openRoom(box: BoxLink) async throws -> AsyncThrowingStream<Data, any Error> {
        let roomsURL = box.url.appending(path: "rooms")
        let task = try Web.strutWebSocket(roomsURL, bearer: box.token)
        task.resume()
        return AsyncThrowingStream { continuation in
            let reader = Task {
                defer { task.cancel(with: .goingAway, reason: nil) }
                do {
                    while !Task.isCancelled {
                        let message = try await task.receive()
                        switch message {
                        case .string(let text):
                            continuation.yield(Data(text.utf8))
                        case .data(let data):
                            continuation.yield(data)
                        @unknown default:
                            break
                        }
                    }
                    continuation.finish()
                } catch {
                    if let httpResponse = (task.response as? HTTPURLResponse) {
                        if httpResponse.statusCode == 401 {
                            continuation.finish(throwing: ServerInboxError.unauthorized)
                            return
                        }
                        if httpResponse.statusCode == 403 {
                            continuation.finish(throwing: ServerInboxError.forbidden(nil))
                            return
                        }
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                task.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    public func fetchInbox(box: BoxLink, limit: Int) async throws -> Data {
        var components = URLComponents(url: box.url.appending(path: "inbox"), resolvingAgainstBaseURL: true)
        components?.queryItems = [
            URLQueryItem(name: "full", value: "1"),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 200)))),
        ]
        guard let url = components?.url else { throw ServerInboxError.invalidPayload }
        let (status, data) = try await Web.requestStrut(
            "GET",
            url,
            bearer: box.token,
            limit: Self.changesLimit,
            what: "inbox messages"
        )
        switch status {
        case 200:
            return data
        case 401:
            throw ServerInboxError.unauthorized
        case 403:
            throw ServerInboxError.forbidden(Self.errorMessage(from: data))
        default:
            throw ServerInboxError.httpStatus(status, Self.errorMessage(from: data))
        }
    }

    public func patchInboxMessage(box: BoxLink, id: String, patch: [String: JSONValue]) async throws {
        let url = box.url.appendingPathComponent("inbox").appendingPathComponent(id)
        let body = try JSONEncoder().encode(JSONValue.object(patch))
        let (status, data) = try await Web.requestStrut(
            "PATCH",
            url,
            json: body,
            bearer: box.token,
            limit: Self.changesLimit,
            what: "update inbox message"
        )
        switch status {
        case 200..<300:
            return
        case 401:
            throw ServerInboxError.unauthorized
        case 403:
            throw ServerInboxError.forbidden(Self.errorMessage(from: data))
        default:
            throw ServerInboxError.httpStatus(status, Self.errorMessage(from: data))
        }
    }

    private static func errorMessage(from data: Data) -> String? {
        (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
    }
}

/// Maintains one `GET /rooms` WebSocket + `GET /inbox/changes` catch-up loop per
/// linked `BoxLink`, committing every raw event to the active `ServerEventStore`
/// (`StrutMessage` in the user's personal Strut graph, or live in-memory fallback
/// when no personal Strut is connected) before firing `onEvent`, and updating the
/// same `StrutMessage` node directly on user interactions.
public actor ServerInboxWatcher {
    public typealias EventHandler = @Sendable (ServerEventIngestResult) async -> Void
    public typealias TokenRefresher = @Sendable (URL) async throws -> BoxLink?
    public typealias SleepFn = @Sendable (TimeInterval) async throws -> Void

    private let cursorStore: any ServerInboxCursorStore
    private let transport: any ServerInboxTransport
    private let fallbackStore: any ServerEventStore
    private let renewLink: TokenRefresher?
    private let onEvent: EventHandler?
    private let sleep: SleepFn
    private let now: @Sendable () -> Date

    private var store: any ServerEventStore
    private var ruleStore: (any ServerAlertRuleStore)?
    private var evaluator: (any ServerAlertEvaluator)?
    private var currentLinks: [URL: BoxLink] = [:]
    private var workers: [URL: Task<Void, Never>] = [:]

    /// Backoff bounds for reconnect retries (seconds).
    private static let initialBackoff: TimeInterval = 1
    private static let maxBackoff: TimeInterval = 30
    /// How long a box whose strut answers 404 for `/inbox/changes` waits before trying again.
    static let noInboxRetry: TimeInterval = 60 * 60
    /// `verdictReason` of an alert filed silent as backlog (`catchUp`).
    public static let backlogReason = "Already on the server when this device started reading it"
    private static let catchUpPageSize = 200

    public init(
        store: (any ServerEventStore)? = nil,
        fallbackStore: (any ServerEventStore)? = nil,
        cursorStore: any ServerInboxCursorStore = InMemoryServerInboxCursorStore(),
        transport: any ServerInboxTransport = URLSessionServerInboxTransport(),
        ruleStore: (any ServerAlertRuleStore)? = nil,
        evaluator: (any ServerAlertEvaluator)? = nil,
        renewLink: TokenRefresher? = nil,
        onEvent: EventHandler? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping SleepFn = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    ) {
        let resolvedFallback = fallbackStore ?? LiveServerEventStore(transport: transport)
        self.fallbackStore = resolvedFallback
        self.store = store ?? resolvedFallback
        self.cursorStore = cursorStore
        self.transport = transport
        self.ruleStore = ruleStore
        self.evaluator = evaluator
        self.renewLink = renewLink
        self.onEvent = onEvent
        self.now = now
        self.sleep = sleep
    }

    /// Switches the active `ServerEventStore` (e.g. when Mac's `BundledStrut` or
    /// Peel Home Strut connects/disconnects; `nil` reverts to the live fallback store).
    public func setStore(_ store: (any ServerEventStore)?) {
        self.store = store ?? fallbackStore
    }

    /// Updates the active `Personal` -> `Server Alerts` Concept store.
    public func setRuleStore(_ ruleStore: (any ServerAlertRuleStore)?) {
        self.ruleStore = ruleStore
    }

    /// Updates the active local alert evaluator wired into fresh-event ingestion.
    public func setEvaluator(_ evaluator: (any ServerAlertEvaluator)?) {
        self.evaluator = evaluator
    }

    /// Persists the resolved wave-one delivery channel (`deliveredVia`) on a stored alert.
    public func recordDelivery(origin: String, id: String, deliveredVia: String) async throws {
        try await store.setDeliveredVia(origin: origin, id: id, deliveredVia: deliveredVia)
    }

    /// Lists non-archived server alerts newest first from the active `ServerEventStore`.
    public func events(
        origin: String? = nil,
        verdict: ServerEventVerdict? = nil,
        includeArchived: Bool = false,
        limit: Int = 200
    ) async -> [ServerEvent] {
        (try? await store.events(origin: origin, verdict: verdict, includeArchived: includeArchived, limit: limit)) ?? []
    }

    /// Returns per-origin server alert counts since `since` from the active `ServerEventStore`.
    public func summaries(since: Date) async -> [String: ServerEventCounts] {
        (try? await store.summaries(since: since)) ?? [:]
    }

    /// Archives silently filtered, un-interacted alerts older than `olderThanDays`
    /// (`status = "archived"` in place on their `StrutMessage` nodes).
    @discardableResult
    public func archiveSilentEvents(
        olderThanDays: Int = ServerEventRetention.defaultSilentRetentionDays
    ) async -> Int {
        (try? await store.archiveSilentEvents(olderThanDays: olderThanDays, now: now())) ?? 0
    }

    /// Reconciles active box watchers against the currently linked boxes.
    public func sync(links: [BoxLink]) {
        let nextByURL = Dictionary(uniqueKeysWithValues: links.map { ($0.url, $0) })
        // Cancel watchers for boxes that were unlinked or forgotten.
        for (url, task) in workers where nextByURL[url] == nil {
            task.cancel()
            workers.removeValue(forKey: url)
            currentLinks.removeValue(forKey: url)
        }
        // Start or refresh watchers for linked boxes.
        for (url, link) in nextByURL {
            let previous = currentLinks[url]
            currentLinks[url] = link
            if workers[url] == nil {
                workers[url] = Task { [weak self] in
                    await self?.runLoop(for: url)
                }
            } else if previous?.token != link.token {
                // Token rotated: restart worker cleanly so the WebSocket uses the fresh token.
                workers[url]?.cancel()
                workers[url] = Task { [weak self] in
                    await self?.runLoop(for: url)
                }
            }
        }
    }

    /// Stops all active box watchers (called when the account locks or closes).
    public func stopAll() {
        for task in workers.values { task.cancel() }
        workers.removeAll()
        currentLinks.removeAll()
    }

    /// Runs a single catch-up pass for `box` via `GET /inbox/changes?cursor=<saved>`,
    /// paginating while `more == true`, upserting each event into the active
    /// `ServerEventStore` and advancing the device-local cursor before firing
    /// `onEvent` for fresh events.
    @discardableResult
    public func catchUp(box: BoxLink) async throws -> [ServerEventIngestResult] {
        var activeBox = box
        var renewed = false
        let origin = InboxEnvelope.normalizeOrigin(activeBox.url.absoluteString)
        var cursor = try cursorStore.serverInboxCursor(origin: origin)
        // No saved cursor (a new link, install or restore): strut answers from
        // the start of the person's inbox, up to its last 1 000 messages. That
        // backlog is kept but filed silent, not evaluated and not notified.
        let backlog = cursor == nil
        var allResults: [ServerEventIngestResult] = []

        while !Task.isCancelled {
            let data: Data
            do {
                data = try await transport.fetchChanges(box: activeBox, cursor: cursor, limit: Self.catchUpPageSize)
            } catch ServerInboxError.unauthorized where !renewed {
                renewed = true
                guard let fresh = try await renewLink?(activeBox.url) else {
                    throw ServerInboxError.unauthorized
                }
                activeBox = fresh
                currentLinks[activeBox.url] = fresh
                continue
            }

            let parsed = try ServerInboxParser.parseChangesResponse(data)
            let batchTimestamp = now()
            var batchResults: [ServerEventIngestResult] = []
            batchResults.reserveCapacity(parsed.items.count)
            for item in parsed.items {
                var ingested = try await store.ingest(
                    item.envelope,
                    origin: origin,
                    rawJSON: item.rawJSON,
                    receivedAt: batchTimestamp
                )
                if backlog, ingested.isFresh {
                    try await store.updateVerdict(
                        origin: origin,
                        id: ingested.event.id,
                        verdict: .silent,
                        reason: Self.backlogReason,
                        deliveredVia: nil
                    )
                    ingested.event.verdict = .silent
                    ingested.event.verdictReason = Self.backlogReason
                }
                batchResults.append(ingested)
            }
            try cursorStore.setServerInboxCursor(parsed.cursor, for: origin, at: batchTimestamp)
            if backlog {
                allResults.append(contentsOf: batchResults)
                cursor = parsed.cursor
                if !parsed.more { break }
                continue
            }

            var evaluatedBatch: [ServerEventIngestResult] = []
            evaluatedBatch.reserveCapacity(batchResults.count)
            for item in batchResults {
                let finalItem = await evaluateIfNeeded(item, serverTitle: activeBox.title)
                evaluatedBatch.append(finalItem)
                if finalItem.isFresh, let onEvent {
                    await onEvent(finalItem)
                }
            }
            allResults.append(contentsOf: evaluatedBatch)
            cursor = parsed.cursor
            if !parsed.more { break }
        }
        return allResults
    }

    /// Processes a single raw `GET /rooms` WebSocket frame: upserts into the active
    /// `ServerEventStore` first, advances the device-local cursor when caught up,
    /// evaluates against local alert rules when an evaluator is active, then notifies
    /// `onEvent` if the event is new or updated.
    @discardableResult
    public func handleRoomFrame(
        _ data: Data,
        box: BoxLink,
        caughtUp: Bool
    ) async throws -> ServerEventIngestResult? {
        guard let (envelope, rawJSON) = try ServerInboxParser.parseRoomFrame(data) else {
            return nil
        }
        // Filed under the box the frame came on, as catch-up files it. The
        // message's own `origin` is whatever the sending workflow set, so
        // trusting it could split one alert into two, or give it another
        // box's name and settings. It stays in the raw envelope.
        let origin = InboxEnvelope.normalizeOrigin(box.url.absoluteString)
        let timestamp = now()
        let ingested = try await store.ingest(
            envelope,
            origin: origin,
            rawJSON: rawJSON,
            receivedAt: timestamp
        )
        if caughtUp {
            let existing = try cursorStore.serverInboxCursor(origin: origin)
            let existingSeq = existing.flatMap(Int64.init) ?? 0
            if envelope.seq > existingSeq {
                try cursorStore.setServerInboxCursor(String(envelope.seq), for: origin, at: timestamp)
            }
        }
        let result = await evaluateIfNeeded(ingested, serverTitle: box.title)
        if result.isFresh, let onEvent {
            await onEvent(result)
        }
        return result
    }

    /// Evaluates any stored events still in `.pending` verdict (e.g. ingested before
    /// the local evaluator or Strut graph became available). Returns the number evaluated.
    @discardableResult
    public func evaluatePendingEvents(limit: Int = 50) async -> Int {
        guard let evaluator else { return 0 }
        guard let pending = try? await store.events(origin: nil, verdict: .pending, includeArchived: false, limit: limit) else {
            return 0
        }
        var evaluated = 0
        for event in pending {
            guard !Task.isCancelled else { break }
            let title = serverTitle(for: event.origin)
            let outcome = await evaluator.evaluate(event: event, serverTitle: title)
            if outcome.verdict != .pending {
                do {
                    try await store.updateVerdict(
                        origin: event.origin,
                        id: event.id,
                        verdict: outcome.verdict,
                        reason: outcome.reason,
                        deliveredVia: nil
                    )
                    evaluated += 1
                } catch {
                    continue
                }
            }
        }
        return evaluated
    }

    /// Interaction hook: updates the alert's `StrutMessage` node directly (`readAt`,
    /// `resolvedAt`, `status`, and `meta`) in the active `ServerEventStore`, and for
    /// `.wanted`/`.noisy` feedback appends/updates the matching `Personal` ->
    /// `Server Alerts` Concept page so the local filter learns from the user.
    @discardableResult
    public func recordInteraction(
        origin: String,
        id: String,
        interaction: ServerEventInteraction,
        at: Date? = nil,
        note: String? = nil,
        serverTitle overrideServerTitle: String? = nil,
        ruleStore overrideRuleStore: (any ServerAlertRuleStore)? = nil
    ) async throws -> ServerEvent? {
        let timestamp = at ?? now()
        guard let event = try await store.recordInteraction(
            origin: origin,
            id: id,
            interaction: interaction,
            at: timestamp
        ) else {
            return nil
        }
        if let feedback = interaction.feedback,
           let activeRuleStore = overrideRuleStore ?? ruleStore {
            let resolvedTitle = overrideServerTitle ?? serverTitle(for: event.origin)
            _ = try await activeRuleStore.recordFeedback(
                event: event,
                feedback: feedback,
                serverTitle: resolvedTitle,
                note: note,
                at: timestamp
            )
        }
        return event
    }

    private func evaluateIfNeeded(
        _ result: ServerEventIngestResult,
        serverTitle: String?
    ) async -> ServerEventIngestResult {
        guard result.isFresh, let evaluator else { return result }
        let outcome = await evaluator.evaluate(event: result.event, serverTitle: serverTitle)
        guard outcome.verdict != .pending else { return result }
        try? await store.updateVerdict(
            origin: result.event.origin,
            id: result.event.id,
            verdict: outcome.verdict,
            reason: outcome.reason,
            deliveredVia: nil
        )
        var updated = result
        updated.event.verdict = outcome.verdict
        updated.event.verdictReason = outcome.reason
        return updated
    }

    private func serverTitle(for origin: String) -> String? {
        let normalized = InboxEnvelope.normalizeOrigin(origin)
        return currentLinks.values.first {
            InboxEnvelope.normalizeOrigin($0.url.absoluteString) == normalized
        }?.title
    }

    // MARK: - Per-box connection loop

    private func runLoop(for url: URL) async {
        var backoff = Self.initialBackoff
        // A refused token is renewed once and retried at once; refused again
        // before a catch-up gets through, the box waits for its links to change.
        var renewedAfterRefusal = false
        while !Task.isCancelled {
            guard var box = currentLinks[url] else { return }
            do {
                // Open WebSocket first so frames arriving during catch-up are captured.
                let stream: AsyncThrowingStream<Data, any Error>
                do {
                    stream = try await transport.openRoom(box: box)
                } catch ServerInboxError.unauthorized {
                    if let fresh = try await renewLink?(url) {
                        box = fresh
                        currentLinks[url] = fresh
                        stream = try await transport.openRoom(box: box)
                    } else {
                        return
                    }
                }

                // Catch up from persistent cursor before allowing WS frames to advance the cursor.
                _ = try await catchUp(box: box)
                backoff = Self.initialBackoff
                renewedAfterRefusal = false

                for try await frame in stream {
                    guard !Task.isCancelled else { return }
                    _ = try? await handleRoomFrame(frame, box: box, caughtUp: true)
                }
            } catch is CancellationError {
                return
            } catch ServerInboxError.forbidden {
                // Box refused access (e.g. member unlinked): stop retrying until links change.
                return
            } catch ServerInboxError.unauthorized {
                guard !renewedAfterRefusal else { return }
                do {
                    // No link kept for this box any more: nothing to renew.
                    guard let fresh = try await renewLink?(url) else { return }
                    currentLinks[url] = fresh
                    renewedAfterRefusal = true
                    continue
                } catch {
                    // Renewing failed (offline, the box is down): back off and try again.
                }
            } catch ServerInboxError.httpStatus(404, _) {
                // The box's strut has no inbox yet (before strut#1435): look
                // again in an hour instead of reconnecting every 30 seconds.
                guard !Task.isCancelled else { return }
                try? await sleep(Self.noInboxRetry)
                backoff = Self.initialBackoff
                continue
            } catch {
                // Transient network or server error: fall through to backoff.
            }

            guard !Task.isCancelled else { return }
            try? await sleep(backoff)
            backoff = min(Self.maxBackoff, backoff * 2)
        }
    }
}
