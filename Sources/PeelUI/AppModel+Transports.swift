import Foundation
import PeelCore
import PeelDiagnostics
import UniformTypeIdentifiers

extension AppModel {
    // MARK: - Protocol lifecycle & Peel Home attachment

    func observeContactLinks(_ storage: Storage) async {
        do {
            for try await links in storage.contactLinkUpdates() where !Task.isCancelled {
                transports.contactLinks = links
            }
        } catch {
            if !Task.isCancelled {
                Diagnostics.note(error: error)
            }
        }
    }

    /// Reads `peel.enabled_protocols` from `engine`, reconciles active plugins in
    /// `protocols` (lazily instantiating newly enabled ones, deactivating & wiping
    /// removed ones), connects enabled plugins to the linked Peel Home box, and
    /// restarts conversation observation if the allowed transport set changed.
    public func reconcileEnabledProtocols(_ engine: Engine) async {
        let next = (try? await engine.enabledProtocols()) ?? .empty
        guard self.engine === engine else { return }
        let previousAllowed = enabledProtocols.allowedTransports
        enabledProtocols = next
        let context = MessagingPluginContext(storage: engine.storage, dataDirectory: engine.storage.storageDirectory)
        do {
            try await protocols.reconcile(enabled: next.protocolSet, context: context)
        } catch {
            Diagnostics.note(error: error)
        }
        guard self.engine === engine else { return }
        await connectEnabledProtocolsFromHomeBox()
        await refreshAllOwnSenderIDs()
        if previousAllowed != next.allowedTransports {
            restartConversationsObservation(engine.storage)
        }
    }

    /// Enables an optional messaging protocol, persists it to `peel.enabled_protocols`,
    /// lazily activates its plugin, and connects it to the linked Peel Home box if present.
    public func enableProtocol(_ id: MessagingProtocolID) async throws {
        let engine = try signedIn()
        let updated = try await engine.enableProtocol(id)
        enabledProtocols = updated
        let context = MessagingPluginContext(storage: engine.storage, dataDirectory: engine.storage.storageDirectory)
        _ = try await protocols.activate(id, context: context)
        await connectProtocolFromHomeBox(id)
        await refreshOwnSenderIDs(for: id)
        restartConversationsObservation(engine.storage)
    }

    /// Removes an optional messaging protocol (`d3 = b`): updates `peel.enabled_protocols`,
    /// unlinks/logs out and wipes all local protocol contacts, messages, `contact_link` entries,
    /// cursors, credentials, and cached media, and refreshes the chat list.
    public func disableAndWipeProtocol(_ id: MessagingProtocolID) async throws {
        let engine = try signedIn()
        let updated = try await engine.disableProtocol(id)
        enabledProtocols = updated
        if await protocols.isActive(id) {
            try await protocols.deactivateAndWipe(id)
        } else {
            // Even if the plugin wasn't instantiated this session, ensure local data is wiped.
            _ = try engine.storage.wipeTransportData(for: id)
        }
        transports.ownSenderIDs[id] = nil
        transports.contactLinks = (try? engine.storage.contactLinks()) ?? []
        if let selectedChat, TransportRouter.unmergedTransport(for: selectedChat) == id.transport {
            destination = nil
        }
        restartConversationsObservation(engine.storage)
    }

    /// Connects all currently enabled & active protocol plugins to the first linked Peel Home box.
    /// Never instantiates or connects disabled protocols.
    public func connectEnabledProtocolsFromHomeBox() async {
        for id in enabledProtocols.protocols {
            await connectProtocolFromHomeBox(id)
        }
    }

    /// Connects one active protocol plugin to the first linked Peel Home box.
    public func connectProtocolFromHomeBox(_ id: MessagingProtocolID) async {
        guard enabledProtocols.contains(id) else { return }
        guard let box = boxes.links.first else { return }
        guard let plugin = await protocols.activePlugin(for: id) else { return }
        await plugin.connectHomeBox(url: box.url, token: box.token)
        await refreshOwnSenderIDs(for: id)
    }

    /// Returns the active plugin for `id`, or `nil` if disabled or not yet activated.
    public func activePlugin(for id: MessagingProtocolID) async -> (any MessagingPlugin)? {
        await protocols.activePlugin(for: id)
    }

    public func refreshOwnSenderIDs(for id: MessagingProtocolID) async {
        if let plugin = await protocols.activePlugin(for: id) {
            transports.ownSenderIDs[id] = await plugin.ownSenderIDs
        } else {
            transports.ownSenderIDs[id] = nil
        }
    }

    private func refreshAllOwnSenderIDs() async {
        for id in MessagingProtocolID.allCases {
            await refreshOwnSenderIDs(for: id)
        }
    }

    // MARK: - Merged contacts & default transport

    public func contactLink(for chat: String) -> ContactLink? {
        transports.contactLink(for: chat)
    }

    public func isMergedContact(_ chat: String) -> Bool {
        transports.isMerged(chat)
    }

    /// Merges any 2 or 3 endpoints across Peel (Sphinx), Signal, and Nostr into
    /// one unified chat and syncs `peel.contact_links` across devices.
    @discardableResult
    public func mergeContact(
        sphinxPubkey: String? = nil,
        signalChatId: String? = nil,
        nostrChatId: String? = nil,
        defaultTransport: DefaultTransport = .lastUsed
    ) async throws -> ContactLink {
        guard let engine else {
            throw PeelError(String(localized: "the account is closed.", table: "Shared"))
        }
        let link = try engine.storage.linkContact(
            sphinxPubkey: sphinxPubkey,
            signalChatId: signalChatId,
            nostrChatId: nostrChatId,
            defaultTransport: defaultTransport
        )
        transports.contactLinks = (try? engine.storage.contactLinks()) ?? transports.contactLinks
        let secondaryIDs = Set(link.chatIDs).subtracting([link.unifiedId])
        if let selectedChat, secondaryIDs.contains(selectedChat) {
            destination = .chat(link.unifiedId)
        }
        if let detailsChat, secondaryIDs.contains(detailsChat) {
            self.detailsChat = link.unifiedId
        }
        Task { _ = try? await engine.syncPreferences() }
        return link
    }

    /// Merges two 1:1 contacts (or adds a 3rd transport to an already-merged
    /// 2-way contact) across Peel (Sphinx), Signal, and Nostr, syncing
    /// `peel.contact_links` across devices.
    @discardableResult
    public func mergeContacts(
        _ chatA: String,
        with chatB: String,
        defaultTransport: DefaultTransport? = nil
    ) async throws -> ContactLink {
        let existingA = contactLink(for: chatA)
        let existingB = contactLink(for: chatB)

        var sphinx = existingA?.sphinxPubkey ?? existingB?.sphinxPubkey
        var signalId = existingA?.signalChatId ?? existingB?.signalChatId
        var nostrId = existingA?.nostrChatId ?? existingB?.nostrChatId

        for chat in [chatA, chatB] {
            if SignalChatID.isDM(chat) {
                signalId = signalId ?? chat
            } else if NostrChatID.isDM(chat) {
                nostrId = nostrId ?? chat
            } else if !SignalChatID.isSignal(chat) && !NostrChatID.isNostr(chat) {
                sphinx = sphinx ?? chat
            }
        }

        let resolvedDefault = defaultTransport
            ?? existingA?.defaultTransport
            ?? existingB?.defaultTransport
            ?? .lastUsed

        return try await mergeContact(
            sphinxPubkey: sphinx,
            signalChatId: signalId,
            nostrChatId: nostrId,
            defaultTransport: resolvedDefault
        )
    }

    /// Unmerges a linked contact and syncs the tombstone via `peel.contact_links`.
    public func unmergeContact(unifiedId: String) async throws {
        guard let engine else {
            throw PeelError(String(localized: "the account is closed.", table: "Shared"))
        }
        try engine.storage.unlinkContact(unifiedId: unifiedId)
        transports.contactLinks = (try? engine.storage.contactLinks()) ?? transports.contactLinks
        transports.clearComposerOverride(for: .chat(unifiedId))
        Task { _ = try? await engine.syncPreferences() }
    }

    /// Removes one transport from a merged contact. If 2 transports remain,
    /// keeps them linked; if fewer than 2 remain, unmerges completely.
    public func unlinkTransport(_ transport: MessageTransport, from unifiedId: String) async throws {
        guard let existing = contactLink(for: unifiedId) else { return }
        let sphinx = transport == .sphinx ? nil : existing.sphinxPubkey
        let signalId = transport == .signal ? nil : existing.signalChatId
        let nostrId = transport == .nostr ? nil : existing.nostrChatId
        let remaining = [sphinx, signalId, nostrId].compactMap { $0 }
        if remaining.count < 2 {
            try await unmergeContact(unifiedId: existing.unifiedId)
            return
        }
        let nextDefault: DefaultTransport = existing.defaultTransport.concreteTransport == transport
            ? .lastUsed
            : existing.defaultTransport
        _ = try await mergeContact(
            sphinxPubkey: sphinx,
            signalChatId: signalId,
            nostrChatId: nostrId,
            defaultTransport: nextDefault
        )
    }

    /// Updates a merged contact's default send transport (`sphinx`, `signal`, `nostr`, or `last_used`).
    @discardableResult
    public func setDefaultTransport(_ mode: DefaultTransport, for unifiedId: String) async throws -> ContactLink? {
        guard let engine else {
            throw PeelError(String(localized: "the account is closed.", table: "Shared"))
        }
        let updated = try engine.storage.setDefaultTransport(mode, for: unifiedId)
        transports.contactLinks = (try? engine.storage.contactLinks()) ?? transports.contactLinks
        Task { _ = try? await engine.syncPreferences() }
        return updated
    }

    // MARK: - Messaging protocol catalog & zero-clutter UI gating

    /// Canonical static catalog of optional messaging protocol plugins shown in Profile.
    /// Zero runtime cost: descriptors carry only static metadata.
    public static let messagingProtocolCatalog: [MessagingPluginDescriptor] = TransportStore.protocolCatalog

    /// True once the user has opted into at least one optional protocol (Signal or Nostr).
    /// When false, Peel stays pure Sphinx with zero protocol UI clutter.
    public var hasEnabledProtocols: Bool {
        !enabledProtocols.isEmpty
    }

    /// Summary label for Profile › Messaging Protocols ("None" when disabled, or the active count).
    public var enabledProtocolsSummary: String {
        TransportStore.protocolsSummary(for: enabledProtocols)
    }

    public func isProtocolEnabled(_ id: MessagingProtocolID) -> Bool {
        enabledProtocols.contains(id)
    }

    /// Whether Contact Details should show multi-transport merge / default-app / NIP-29 controls.
    /// Hidden completely when no optional protocols are enabled (zero-clutter pure Sphinx).
    public func showsContactTransportControls(for conversation: Conversation) -> Bool {
        TransportStore.showsContactTransportControls(
            for: conversation,
            enabled: enabledProtocols,
            agentChat: agentChat
        )
    }

    /// Whether the composer should show the transport selector / indicator pill for `chat`.
    /// Hidden completely when no optional protocols are enabled.
    public func showsComposerTransportPill(for chat: String) -> Bool {
        transports.showsComposerTransportPill(for: chat, enabled: enabledProtocols)
    }

    /// Unmerged 1:1 contacts on enabled transports not yet linked to `chat`.
    public func availableContactsToMerge(for chat: String) -> [Conversation] {
        transports.availableContactsToMerge(
            for: chat,
            conversations: conversations,
            enabled: enabledProtocols,
            agentChat: agentChat
        )
    }

    /// Default app choices valid for `link`: each linked enabled transport plus `Reply via last app`.
    public func availableDefaultTransports(for link: ContactLink) -> [DefaultTransport] {
        TransportStore.availableDefaultTransports(for: link, enabled: enabledProtocols)
    }

    // MARK: - Active transport & composer state

    /// The transport that will send the next message from `composer`.
    public func activeTransport(for chat: String, in composer: ComposerID) -> MessageTransport {
        let messages: [Message]
        if selectedChat == chat {
            messages = timeline.messages
        } else if let latest = try? engine?.storage.latestRoutableMessage(in: chat) {
            messages = [latest]
        } else {
            messages = []
        }
        return transports.activeTransport(for: chat, in: composer, messages: messages)
    }

    /// Whether Sphinx-only controls (send sats, boosts, paid attachments) should
    /// be shown in `composer`. Hidden whenever sending via an optional protocol.
    public func showsSphinxControls(for composer: ComposerID) -> Bool {
        guard let chat = composer.chat else { return false }
        return activeTransport(for: chat, in: composer) == .sphinx
    }

    /// Starts editing a message in `composer`, prefilling its draft.
    public func startEditingMessage(_ message: Message, in composer: ComposerID) {
        guard message.isSignal, message.fromMe, !message.deleted, message.signalTimestamp != nil else { return }
        transports.startEditing(message, in: composer)
        replyTargets[composer] = nil
        drafts[composer] = message.content ?? ""
        composerFocus[composer, default: 0] += 1
    }

    public func cancelEditingMessage(in composer: ComposerID) {
        transports.cancelEditing(in: composer)
        drafts[composer] = nil
    }

    // MARK: - Generic plugin dispatch (`ProtocolRegistry` / `MessagingPlugin`)

    func sendViaProtocol(
        _ protocolID: MessagingProtocolID,
        text: String,
        files: [URL],
        reply: Message?,
        chat: String,
        composer: ComposerID
    ) async -> Bool {
        guard let plugin = await protocols.activePlugin(for: protocolID) else {
            let name = (await protocols.descriptor(for: protocolID))?.displayName ?? protocolID.rawValue.capitalized
            conversationNotices[chat] = String(localized: "\(name) is not enabled or connected.", table: "Shared")
            return false
        }
        let link = contactLink(for: chat)
        let targetChatId = TransportRouter.targetChatId(for: chat, link: link, transport: protocolID.transport)
        defer { transports.clearComposerOverride(for: composer) }

        if files.isEmpty {
            do {
                try await plugin.send(chat: targetChatId, text: text, replyToMessage: reply)
                sent(in: chat)
                return true
            } catch {
                conversationNotices[chat] = PeelError.noted(
                    error,
                    couldNot: String(localized: "send via \(plugin.descriptor.displayName)", table: "Shared")
                )
                replyTargets[composer] = reply
                return false
            }
        }

        var failed: [(file: URL, reason: String)] = []
        var textSent = false
        for (index, file) in files.enumerated() {
            let isLast = index == files.count - 1
            let caption = isLast && !text.isEmpty ? text : nil
            let fileReply = index == 0 ? reply : nil
            do {
                let data = try Data(contentsOf: file)
                let mimeType = Self.transportMimeType(for: file)
                try await plugin.sendAttachment(
                    chat: targetChatId,
                    data: data,
                    mimeType: mimeType,
                    filename: file.lastPathComponent,
                    caption: caption,
                    replyToMessage: fileReply
                )
                if IncomingFiles.owns(file) {
                    release(file)
                }
                if isLast { textSent = true }
                sent(in: chat)
            } catch {
                failed.append((
                    file,
                    PeelError.noted(
                        error,
                        couldNot: String(localized: "send \(file.lastPathComponent) via \(plugin.descriptor.displayName)", table: "Shared")
                    )
                ))
            }
        }
        if !failed.isEmpty {
            conversationNotices[chat] = failed.map(\.reason).joined(separator: " ")
            pendingFiles[composer, default: []].insert(contentsOf: failed.map(\.file), at: 0)
            if replyTargets[composer] == nil { replyTargets[composer] = reply }
        }
        return textSent
    }

    func submitProtocolEdit(_ text: String, editing message: Message, in composer: ComposerID) async -> Bool {
        guard let chat = composer.chat else { return false }
        let trimmed = text.trimmed
        guard !trimmed.isEmpty, let protocolID = MessagingProtocolID(transport: message.messageTransport) else {
            transports.cancelEditing(in: composer)
            return false
        }
        guard let plugin = await protocols.activePlugin(for: protocolID) else {
            conversationNotices[chat] = String(localized: "\(protocolID.rawValue.capitalized) is not connected.", table: "Shared")
            return false
        }
        transports.cancelEditing(in: composer)
        conversationNotices[chat] = nil
        do {
            try await plugin.edit(message: message, text: trimmed)
            return true
        } catch {
            conversationNotices[chat] = PeelError.noted(error, couldNot: String(localized: "edit message", table: "Shared"))
            return false
        }
    }

    public func sendProtocolReaction(emoji: String, to message: Message, remove: Bool = false) async {
        guard let protocolID = MessagingProtocolID(transport: message.messageTransport) else { return }
        guard let plugin = await protocols.activePlugin(for: protocolID) else {
            conversationNotices[message.chat] = String(localized: "\(protocolID.rawValue.capitalized) is not connected.", table: "Shared")
            return
        }
        do {
            try await plugin.react(to: message, emoji: emoji, remove: remove)
        } catch {
            conversationNotices[message.chat] = PeelError.noted(error, couldNot: String(localized: "react", table: "Shared"))
        }
    }

    public func deleteProtocolMessage(_ message: Message, via protocolID: MessagingProtocolID) async {
        guard let plugin = await protocols.activePlugin(for: protocolID) else {
            conversationNotices[message.chat] = String(localized: "\(protocolID.rawValue.capitalized) is not connected.", table: "Shared")
            return
        }
        do {
            try await plugin.delete(message: message)
        } catch {
            conversationNotices[message.chat] = PeelError.noted(error, couldNot: String(localized: "delete message", table: "Shared"))
        }
    }

    func markProtocolRead(_ chatId: String, via protocolID: MessagingProtocolID) async {
        guard let plugin = await protocols.activePlugin(for: protocolID) else { return }
        try? await plugin.markRead(chat: chatId)
    }

    /// Downloads (or returns cached) attachment from an optional protocol plugin as
    /// `DownloadedAttachment` so existing image, video, voice, and file tiles render uniformly.
    func downloadProtocolAttachment(_ message: Message, via protocolID: MessagingProtocolID) async throws -> DownloadedAttachment {
        let first = message.signalAttachments.first
        let kind = message.attachmentKind ?? .file
        let fileName = first?.filename ?? message.fileName

        if let localPath = message.signalLocalPath ?? first?.localPath,
           FileManager.default.fileExists(atPath: localPath) {
            let url = URL(fileURLWithPath: localPath)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(first?.size ?? message.fileSize ?? 0)
            return DownloadedAttachment(file: url, kind: kind, fileName: fileName, size: size, cached: true)
        }

        guard let plugin = await protocols.activePlugin(for: protocolID) else {
            throw PeelError(String(localized: "\(protocolID.rawValue.capitalized) is not connected.", table: "Shared"))
        }
        let url = try await plugin.downloadAttachment(for: message)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(first?.size ?? message.fileSize ?? 0)
        return DownloadedAttachment(file: url, kind: kind, fileName: fileName, size: size, cached: false)
    }

    /// Determines a MIME type for any local file sent over an optional messaging protocol.
    public static func transportMimeType(for url: URL) -> String {
        if let type = UTType(filenameExtension: url.pathExtension),
           let mime = type.preferredMIMEType {
            if mime == "audio/x-m4a" { return "audio/mp4" }
            return mime
        }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "ogg", "oga": return "audio/ogg"
        case "wav": return "audio/wav"
        case "pdf": return "application/pdf"
        case "txt": return "text/plain"
        default: return "application/octet-stream"
        }
    }
}
