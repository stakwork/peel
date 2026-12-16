import Foundation
import Observation
import PeelCore
import PeelDiagnostics

/// Manages the Nostr account state, relay connection (Peel Home or local Mac
/// `NostrSidecar`), key/NIP-46 sign-in lifecycle, relay/Blossom settings, and
/// NIP-29 group browsing for both Mac and iPhone (`AppModel.nostr`).
@MainActor @Observable
public final class NostrStore {
    public enum EndpointSource: Equatable, Sendable {
        case none
        case home(URL)
        case localMac(URL)

        public var isConnected: Bool { self != .none }

        public var label: String {
            switch self {
            case .none:
                return String(localized: "Not connected", table: "Shared")
            case .home(let url):
                return url.host ?? url.absoluteString
            case .localMac:
                return String(localized: "This Mac (local)", table: "Shared")
            }
        }
    }

    public private(set) var source: EndpointSource = .none
    public private(set) var status: NostrAuthStatus = NostrAuthStatus()
    public private(set) var bunkerConnectURI: String?
    public private(set) var connectingBunker = false
    public private(set) var working = false
    public var problem: String?

    /// NIP-29 groups discovered from the last `browseNip29Groups(relay:)` call.
    public private(set) var discoveredGroups: [NostrNip29Group] = []
    public private(set) var browsingRelay: String = ""
    public private(set) var browsingGroups = false

    @ObservationIgnored public private(set) var engine: NostrEngine?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var bunkerPollTask: Task<Void, Never>?

    public var isConnected: Bool { status.connected }

    public init() {}

    // MARK: - Connection lifecycle

    public func connect(endpoint: NostrRelayEndpoint, source: EndpointSource, storage: Storage) {
        if self.source == source, engine != nil { return }
        connect(client: HTTPNostrRelayClient(endpoint: endpoint), source: source, storage: storage)
    }

    public func connect(client: any NostrRelayTransport, source: EndpointSource, storage: Storage) {
        disconnect()
        let nostrEngine = NostrEngine(storage: storage, client: client)
        self.engine = nostrEngine
        self.source = source
        self.problem = nil
        eventsTask = Task { [weak self] in
            let stream = await nostrEngine.events
            for await event in stream where !Task.isCancelled {
                await self?.handle(event)
            }
        }
        Task { [weak self] in
            await self?.refreshStatus()
        }
    }

    public func disconnect() {
        bunkerPollTask?.cancel()
        bunkerPollTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        if let engine {
            Task { await engine.close() }
        }
        engine = nil
        source = .none
        connectingBunker = false
        bunkerConnectURI = nil
    }

    public func close() {
        disconnect()
        status = NostrAuthStatus()
        discoveredGroups = []
        browsingRelay = ""
        browsingGroups = false
        problem = nil
    }

    private func handle(_ event: NostrEngine.Event) async {
        switch event {
        case .authStatus(let newStatus):
            status = newStatus
            if newStatus.connected {
                connectingBunker = false
                bunkerConnectURI = nil
                bunkerPollTask?.cancel()
                bunkerPollTask = nil
                problem = nil
            } else if let err = newStatus.error, !err.isEmpty {
                problem = err
            }
        case .error(let message):
            problem = message
        case .message, .reaction, .deleted:
            break
        }
    }

    // MARK: - Auth & Sync

    public func refreshStatus() async {
        guard let engine else { return }
        do {
            let current = try await engine.refreshAuthStatus()
            status = current
            problem = current.error
            if current.connected {
                connectingBunker = false
                bunkerConnectURI = nil
                _ = try? await engine.syncChats()
                _ = try? await engine.catchUp()
                await engine.startStream()
            }
        } catch {
            problem = PeelError.readable(error)
        }
    }

    public func syncNow() async {
        guard let engine else { return }
        working = true
        problem = nil
        defer { working = false }
        await refreshStatus()
    }

    /// Sign in with an `nsec`, 64-char hex private key, 12-word NIP-06 seed phrase,
    /// or generate a new keypair (`generate: true`).
    @discardableResult
    public func signInWithKey(
        nsec: String? = nil,
        hex: String? = nil,
        mnemonic: String? = nil,
        generate: Bool = false
    ) async -> Bool {
        guard let engine else {
            problem = String(localized: "Connect to Peel Home or start the local Nostr sidecar first.", table: "Shared")
            return false
        }
        working = true
        problem = nil
        defer { working = false }
        cancelBunkerQR()
        do {
            let result = try await engine.signInWithKey(nsec: nsec, hex: hex, mnemonic: mnemonic, generate: generate)
            status.connected = result.connected
            status.pubkey = result.pubkey
            status.npub = result.npub
            status.mode = result.mode
            await refreshStatus()
            return true
        } catch {
            problem = PeelError.readable(error)
            return false
        }
    }

    /// Sign in with a NIP-46 `bunker://` URI.
    @discardableResult
    public func signInWithBunker(uri: String) async -> Bool {
        guard let engine else {
            problem = String(localized: "Connect to Peel Home or start the local Nostr sidecar first.", table: "Shared")
            return false
        }
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            problem = String(localized: "Enter a bunker:// URI.", table: "Shared")
            return false
        }
        working = true
        problem = nil
        defer { working = false }
        cancelBunkerQR()
        do {
            let result = try await engine.signInWithBunker(uri: trimmed)
            status.connected = result.connected
            status.pubkey = result.pubkey
            status.npub = result.npub
            status.mode = result.mode
            await refreshStatus()
            return true
        } catch {
            problem = PeelError.readable(error)
            return false
        }
    }

    /// Starts a NIP-46 `nostrconnect://` QR handshake and polls until approved.
    public func startBunkerQR(relays: [String]? = nil, name: String = "Peel") async {
        guard let engine else {
            problem = String(localized: "Connect to Peel Home or start the local Nostr sidecar first.", table: "Shared")
            return
        }
        working = true
        problem = nil
        defer { working = false }
        do {
            let uri = try await engine.startBunkerQR(relays: relays, name: name)
            bunkerConnectURI = uri
            connectingBunker = true
            startBunkerPolling(engine)
        } catch {
            connectingBunker = false
            bunkerConnectURI = nil
            problem = PeelError.readable(error)
        }
    }

    public func cancelBunkerQR() {
        bunkerPollTask?.cancel()
        bunkerPollTask = nil
        connectingBunker = false
        bunkerConnectURI = nil
    }

    private func startBunkerPolling(_ engine: NostrEngine) {
        bunkerPollTask?.cancel()
        bunkerPollTask = Task { [weak self] in
            for _ in 0..<90 {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                do {
                    let current = try await engine.refreshAuthStatus()
                    guard let self else { return }
                    self.status = current
                    if current.connected {
                        self.connectingBunker = false
                        self.bunkerConnectURI = nil
                        self.problem = nil
                        _ = try? await engine.syncChats()
                        _ = try? await engine.catchUp()
                        await engine.startStream()
                        return
                    }
                    if let err = current.error, !err.isEmpty {
                        self.problem = err
                    }
                } catch {
                    // Keep polling through transient network blips while user approves signer.
                }
            }
            if let self, !self.status.connected {
                self.connectingBunker = false
            }
        }
    }

    @discardableResult
    public func updateConfig(relays: [String]? = nil, blossomServers: [String]? = nil) async -> Bool {
        guard let engine else { return false }
        working = true
        problem = nil
        defer { working = false }
        do {
            let updated = try await engine.updateConfig(relays: relays, blossomServers: blossomServers)
            status.relays = updated.relays
            status.blossomServers = updated.blossomServers
            return true
        } catch {
            problem = PeelError.readable(error)
            return false
        }
    }

    public func logout() async {
        guard let engine else { return }
        working = true
        problem = nil
        defer { working = false }
        cancelBunkerQR()
        do {
            try await engine.logout()
            status = NostrAuthStatus()
            discoveredGroups = []
        } catch {
            problem = PeelError.readable(error)
        }
    }

    // MARK: - NIP-29 Relay Groups

    public func browseNip29Groups(relay: String) async {
        guard let engine else {
            problem = String(localized: "Nostr is not connected.", table: "Shared")
            return
        }
        let trimmed = relay.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        browsingRelay = trimmed
        browsingGroups = true
        problem = nil
        defer { browsingGroups = false }
        do {
            discoveredGroups = try await engine.listNip29Groups(relay: trimmed)
        } catch {
            discoveredGroups = []
            problem = PeelError.readable(error)
        }
    }

    @discardableResult
    public func joinNip29Group(
        relay: String,
        groupId: String,
        inviteCode: String? = nil,
        name: String? = nil
    ) async -> NostrNip29Group? {
        guard let engine else {
            problem = String(localized: "Nostr is not connected.", table: "Shared")
            return nil
        }
        working = true
        problem = nil
        defer { working = false }
        do {
            let joined = try await engine.joinNip29Group(
                relay: relay,
                groupId: groupId,
                inviteCode: inviteCode?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                name: name
            )
            _ = try? await engine.syncChats()
            return joined
        } catch {
            problem = PeelError.readable(error)
            return nil
        }
    }

    @discardableResult
    public func leaveNip29Group(chatId: String) async -> Bool {
        guard let engine else {
            problem = String(localized: "Nostr is not connected.", table: "Shared")
            return false
        }
        working = true
        problem = nil
        defer { working = false }
        do {
            try await engine.leaveNip29Group(chatId: chatId)
            return true
        } catch {
            problem = PeelError.readable(error)
            return false
        }
    }

    // MARK: - Merge helpers

    /// Unmerged Nostr 1:1 contacts available to merge with another transport.
    public func availableNostrContactsToMerge(
        in conversations: [Conversation],
        contactLinks: [ContactLink]
    ) -> [Conversation] {
        let linkedNostrIDs = Set(contactLinks.compactMap(\.nostrChatId))
        return conversations.filter { conversation in
            conversation.isNostr
                && !conversation.isNostrGroup
                && NostrChatID.isDM(conversation.chat)
                && !linkedNostrIDs.contains(conversation.chat)
        }
    }
}
