import Foundation
import PeelCore
import PeelDiagnostics

extension AppModel {
    // MARK: - Connection

    /// Connects `nostr` to the first linked Peel Home box (when no local Mac
    /// sidecar is already attached). Safe to call repeatedly whenever boxes change.
    public func connectNostrFromHomeBox() {
        guard let storage = engine?.storage else { return }
        if case .localMac = nostr.source, nostr.engine != nil { return }
        guard let box = boxes.links.first else { return }
        if let endpoint = NostrRelayEndpoint(baseURL: box.url, token: box.token) {
            nostr.connect(endpoint: endpoint, source: .home(box.url), storage: storage)
        }
    }

    // MARK: - Generalized 3-transport merging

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

    /// Unmerged 1:1 contacts on transports not yet linked to `chat`.
    public func availableContactsToMerge(for chat: String) -> [Conversation] {
        let existing = contactLink(for: chat)
        var present: Set<MessageTransport> = []
        if let existing {
            present = Set(existing.linkedTransports)
        } else {
            present.insert(TransportRouter.unmergedTransport(for: chat))
        }

        let linkedChats = Set(signal.contactLinks.flatMap(\.chatIDs))
        return conversations.filter { conversation in
            guard conversation.chat != chat,
                  conversation.chat != agentChat,
                  !conversation.isTribe,
                  !conversation.isSignalGroup,
                  !conversation.isNostrGroup,
                  !linkedChats.contains(conversation.chat) else {
                return false
            }
            let transport = conversation.messageTransport
            guard !present.contains(transport) else { return false }
            switch transport {
            case .sphinx: return true
            case .signal: return SignalChatID.isDM(conversation.chat)
            case .nostr: return NostrChatID.isDM(conversation.chat)
            }
        }
    }

    /// Default app choices valid for `link`: each linked transport plus `Reply via last app`.
    public func availableDefaultTransports(for link: ContactLink) -> [DefaultTransport] {
        var modes: [DefaultTransport] = []
        if link.supports(.sphinx) { modes.append(.sphinx) }
        if link.supports(.nostr) { modes.append(.nostr) }
        if link.supports(.signal) { modes.append(.signal) }
        modes.append(.lastUsed)
        return modes
    }

    // MARK: - Sending & all-format Nostr actions

    func sendNostr(
        text: String,
        files: [URL],
        reply: Message?,
        chat: String,
        composer: ComposerID
    ) async -> Bool {
        guard let nostrEngine = nostr.engine else {
            conversationNotices[chat] = String(localized: "Nostr is not connected. Sign in to Nostr in Connections first.", table: "Shared")
            return false
        }
        let link = contactLink(for: chat)
        let targetChatId = TransportRouter.targetChatId(for: chat, link: link, transport: .nostr)
        let replyTo: String? = reply.flatMap { parent in
            guard parent.isNostr else { return nil }
            return parent.nostrEventId
        }
        defer { signal.clearComposerOverride(for: composer) }

        if files.isEmpty {
            do {
                _ = try await nostrEngine.sendText(text, in: targetChatId, replyTo: replyTo)
                sent(in: chat)
                return true
            } catch {
                conversationNotices[chat] = PeelError.noted(error, couldNot: String(localized: "send via Nostr", table: "Shared"))
                replyTargets[composer] = reply
                return false
            }
        }

        var failed: [(file: URL, reason: String)] = []
        var textSent = false
        for (index, file) in files.enumerated() {
            let isLast = index == files.count - 1
            let caption = isLast && !text.isEmpty ? text : nil
            let fileReplyTo = index == 0 ? replyTo : nil
            do {
                let data = try Data(contentsOf: file)
                let mimeType = Self.signalMimeType(for: file)
                _ = try await nostrEngine.sendAttachment(
                    data: data,
                    mimeType: mimeType,
                    filename: file.lastPathComponent,
                    caption: caption,
                    in: targetChatId,
                    replyTo: fileReplyTo
                )
                if IncomingFiles.owns(file) {
                    release(file)
                }
                if isLast { textSent = true }
                sent(in: chat)
            } catch {
                failed.append((file, PeelError.noted(error, couldNot: String(localized: "send \(file.lastPathComponent) via Nostr", table: "Shared"))))
            }
        }
        if !failed.isEmpty {
            conversationNotices[chat] = failed.map(\.reason).joined(separator: " ")
            pendingFiles[composer, default: []].insert(contentsOf: failed.map(\.file), at: 0)
            if replyTargets[composer] == nil { replyTargets[composer] = reply }
        }
        return textSent
    }

    public func sendNostrReaction(emoji: String, to message: Message) async {
        guard message.isNostr, let targetEventId = message.nostrEventId else { return }
        guard let nostrEngine = nostr.engine else {
            conversationNotices[message.chat] = String(localized: "Nostr is not connected.", table: "Shared")
            return
        }
        let targetPubkey: String? = message.fromMe
            ? nostr.status.pubkey
            : NostrChatID.pubkey(from: message.chat)
        do {
            try await nostrEngine.sendReaction(
                emoji: emoji,
                targetEventId: targetEventId,
                targetPubkey: targetPubkey,
                in: message.chat
            )
        } catch {
            conversationNotices[message.chat] = PeelError.noted(error, couldNot: String(localized: "react", table: "Shared"))
        }
    }

    public func deleteNostrMessage(_ message: Message) async {
        guard message.isNostr, let targetEventId = message.nostrEventId else { return }
        guard let nostrEngine = nostr.engine else {
            conversationNotices[message.chat] = String(localized: "Nostr is not connected.", table: "Shared")
            return
        }
        do {
            _ = try await nostrEngine.deleteMessage(targetEventId: targetEventId, in: message.chat)
        } catch {
            conversationNotices[message.chat] = PeelError.noted(error, couldNot: String(localized: "delete message", table: "Shared"))
        }
    }

    func markNostrRead(_ nostrChatId: String) async {
        guard NostrChatID.isNostr(nostrChatId) else { return }
        if let nostrEngine = nostr.engine {
            try? await nostrEngine.markRead(chatId: nostrChatId)
        } else if let storage = engine?.storage {
            try? storage.markNostrChatRead(chatId: nostrChatId)
        }
    }

    /// Downloads (or returns cached) Nostr attachment as `DownloadedAttachment`
    /// so existing image, video, voice, and file tiles render it uniformly.
    func downloadNostrAttachment(_ message: Message) async throws -> DownloadedAttachment {
        let first = message.signalAttachments.first
        let kind = message.attachmentKind ?? .file
        let fileName = first?.filename ?? message.fileName

        if let localPath = message.signalLocalPath ?? first?.localPath,
           FileManager.default.fileExists(atPath: localPath) {
            let url = URL(fileURLWithPath: localPath)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(first?.size ?? message.fileSize ?? 0)
            return DownloadedAttachment(file: url, kind: kind, fileName: fileName, size: size, cached: true)
        }

        guard let attachmentID = first?.id else {
            throw PeelError(String(localized: "Nostr attachment is missing its ID.", table: "Shared"))
        }
        guard let nostrEngine = nostr.engine else {
            throw PeelError(String(localized: "Nostr is not connected.", table: "Shared"))
        }
        let url = try await nostrEngine.downloadAttachment(id: attachmentID, forMessageID: message.id)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(first?.size ?? message.fileSize ?? 0)
        return DownloadedAttachment(file: url, kind: kind, fileName: fileName, size: size, cached: false)
    }

    @discardableResult
    public func leaveNostrGroup(_ chatId: String) async -> Bool {
        guard NostrChatID.isNip29(chatId) else { return false }
        let ok = await nostr.leaveNip29Group(chatId: chatId)
        if !ok, let problem = nostr.problem {
            conversationNotices[chatId] = problem
        }
        return ok
    }
}
