import Foundation
import Observation
import PeelCore
import PeelDiagnostics

/// Manages the Signal linked-device state, relay connection (Peel Home or local
/// Mac `SignalSidecar`), merged-contact links, composer overrides, and editing
/// state for both Mac and iPhone (`AppModel.signal`).
@MainActor @Observable
public final class SignalStore {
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
    public private(set) var status: SignalLinkStatus = SignalLinkStatus(linked: false)
    public private(set) var linkingURI: String?
    public private(set) var linking = false
    public private(set) var working = false
    public var problem: String?

    /// Live-observed merged contacts (`contact_link` table).
    public var contactLinks: [ContactLink] = []

    /// Per-composer explicit transport override (cleared after each send).
    public var composerOverrides: [ComposerID: MessageTransport] = [:]

    /// Signal message currently being edited in a composer.
    public var editingMessages: [ComposerID: Message] = [:]

    /// Active typing indicators by Signal chat ID.
    public private(set) var typingChats: Set<String> = []

    @ObservationIgnored public private(set) var engine: SignalEngine?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var linkPollTask: Task<Void, Never>?

    public var isLinked: Bool { status.linked }

    public init() {}

    // MARK: - Connection lifecycle

    public func connect(endpoint: SignalRelayEndpoint, source: EndpointSource, storage: Storage) {
        if self.source == source, engine != nil { return }
        connect(client: HTTPSignalRelayClient(endpoint: endpoint), source: source, storage: storage)
    }

    public func connect(client: any SignalRelayTransport, source: EndpointSource, storage: Storage) {
        disconnect()
        let signalEngine = SignalEngine(storage: storage, client: client)
        self.engine = signalEngine
        self.source = source
        self.problem = nil
        eventsTask = Task { [weak self] in
            let stream = await signalEngine.events
            for await event in stream where !Task.isCancelled {
                await self?.handle(event)
            }
        }
        Task { [weak self] in
            await self?.refreshStatus()
        }
    }

    public func disconnect() {
        linkPollTask?.cancel()
        linkPollTask = nil
        eventsTask?.cancel()
        eventsTask = nil
        if let engine {
            Task { await engine.close() }
        }
        engine = nil
        source = .none
        linking = false
        linkingURI = nil
        typingChats = []
    }

    public func close() {
        disconnect()
        status = SignalLinkStatus(linked: false)
        contactLinks = []
        composerOverrides = [:]
        editingMessages = [:]
        problem = nil
    }

    private func handle(_ event: SignalEngine.Event) async {
        switch event {
        case .linkStatus(let newStatus):
            status = newStatus
            if newStatus.linked {
                linking = false
                linkingURI = nil
                linkPollTask?.cancel()
                linkPollTask = nil
                problem = nil
            } else if let err = newStatus.error, !err.isEmpty {
                problem = err
            }
        case .typing(let chatId, _, let active):
            if active {
                typingChats.insert(chatId)
            } else {
                typingChats.remove(chatId)
            }
        case .error(let message):
            problem = message
        case .message, .reaction, .edited, .deleted, .receipt:
            break
        }
    }

    // MARK: - Provisioning (QR link & unlink)

    public func refreshStatus() async {
        guard let engine else { return }
        do {
            let current = try await engine.refreshLinkStatus()
            status = current
            problem = current.error
            if current.linked {
                linking = false
                linkingURI = nil
                _ = try? await engine.syncChats()
                _ = try? await engine.catchUp()
                await engine.startStream()
            }
        } catch {
            problem = PeelError.readable(error)
        }
    }

    public func startLinking(deviceName: String = "Peel") async {
        guard let engine else {
            problem = String(localized: "Connect to Peel Home or start the local Signal sidecar first.", table: "Shared")
            return
        }
        working = true
        problem = nil
        defer { working = false }
        do {
            let uri = try await engine.startLink(deviceName: deviceName)
            linkingURI = uri
            linking = true
            startLinkPolling(engine)
        } catch {
            linking = false
            linkingURI = nil
            problem = PeelError.readable(error)
        }
    }

    public func cancelLinking() {
        linkPollTask?.cancel()
        linkPollTask = nil
        linking = false
        linkingURI = nil
    }

    private func startLinkPolling(_ engine: SignalEngine) {
        linkPollTask?.cancel()
        linkPollTask = Task { [weak self] in
            for _ in 0..<90 {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                do {
                    let current = try await engine.refreshLinkStatus()
                    guard let self else { return }
                    self.status = current
                    if current.linked {
                        self.linking = false
                        self.linkingURI = nil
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
                    // Keep polling through transient network blips while user scans QR.
                }
            }
            if let self, !self.status.linked {
                self.linking = false
            }
        }
    }

    public func unlink() async {
        guard let engine else { return }
        working = true
        problem = nil
        defer { working = false }
        cancelLinking()
        do {
            try await engine.unlink()
            status = SignalLinkStatus(linked: false)
        } catch {
            problem = PeelError.readable(error)
        }
    }

    // MARK: - Merged contacts & routing helpers

    public func contactLink(for chat: String) -> ContactLink? {
        contactLinks.first { $0.unifiedId == chat || $0.sphinxPubkey == chat || $0.signalChatId == chat }
    }

    public func isMerged(_ chat: String) -> Bool {
        contactLink(for: chat) != nil
    }

    /// Unmerged Signal 1:1 contacts available to merge with a Sphinx contact.
    public func availableSignalContactsToMerge(in conversations: [Conversation]) -> [Conversation] {
        let linkedSignalIDs = Set(contactLinks.map(\.signalChatId))
        return conversations.filter { conversation in
            conversation.isSignal
                && !conversation.isSignalGroup
                && SignalChatID.isDM(conversation.chat)
                && !linkedSignalIDs.contains(conversation.chat)
        }
    }

    /// Unmerged Sphinx 1:1 contacts available to merge with a Signal 1:1 contact.
    public func availableSphinxContactsToMerge(in conversations: [Conversation], excludingAgent agentChat: String?) -> [Conversation] {
        let linkedSphinxIDs = Set(contactLinks.map(\.sphinxPubkey))
        return conversations.filter { conversation in
            !conversation.isTribe
                && !conversation.isSignal
                && conversation.chat != agentChat
                && !linkedSphinxIDs.contains(conversation.chat)
        }
    }

    /// Resolves the active send transport for `chat` in `composer`.
    public func activeTransport(
        for chat: String,
        in composer: ComposerID,
        messages: [Message]
    ) -> MessageTransport {
        TransportRouter.resolve(
            chat: chat,
            link: contactLink(for: chat),
            messages: messages,
            composerOverride: composerOverrides[composer]
        )
    }

    public func setComposerOverride(_ transport: MessageTransport?, for composer: ComposerID) {
        composerOverrides[composer] = transport
    }

    public func clearComposerOverride(for composer: ComposerID) {
        composerOverrides[composer] = nil
    }

    public func startEditing(_ message: Message, in composer: ComposerID) {
        guard message.isSignal, message.fromMe, !message.deleted, message.signalTimestamp != nil else { return }
        editingMessages[composer] = message
    }

    public func cancelEditing(in composer: ComposerID) {
        editingMessages[composer] = nil
    }
}
