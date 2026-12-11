import Foundation
import PeelCore
import PeelDiagnostics
import UniformTypeIdentifiers

extension AppModel {
    // MARK: - Observation & connection

    func observeContactLinks(_ storage: Storage) async {
        do {
            for try await links in storage.contactLinkUpdates() where !Task.isCancelled {
                signal.contactLinks = links
            }
        } catch {
            if !Task.isCancelled {
                Diagnostics.note(error: error)
            }
        }
    }

    /// Connects `signal` to the first linked Peel Home box (when no local Mac
    /// sidecar is already attached). Safe to call repeatedly whenever boxes change.
    public func connectSignalFromHomeBox() {
        guard let storage = engine?.storage else { return }
        if case .localMac = signal.source, signal.engine != nil { return }
        guard let box = boxes.links.first else { return }
        if let endpoint = SignalRelayEndpoint(baseURL: box.url, token: box.token) {
            signal.connect(endpoint: endpoint, source: .home(box.url), storage: storage)
        }
    }

    // MARK: - Merged contacts & default transport

    public func contactLink(for chat: String) -> ContactLink? {
        signal.contactLink(for: chat)
    }

    public func isMergedContact(_ chat: String) -> Bool {
        signal.isMerged(chat)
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
        signal.contactLinks = (try? engine.storage.contactLinks()) ?? signal.contactLinks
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

    /// Unmerges a linked contact and syncs the tombstone via `peel.signal_links`.
    public func unmergeContact(unifiedId: String) async throws {
        guard let engine else {
            throw PeelError(String(localized: "the account is closed.", table: "Shared"))
        }
        try engine.storage.unlinkContact(unifiedId: unifiedId)
        signal.contactLinks = (try? engine.storage.contactLinks()) ?? signal.contactLinks
        signal.clearComposerOverride(for: .chat(unifiedId))
        Task { _ = try? await engine.syncPreferences() }
    }

    /// Updates a merged contact's default send transport (`sphinx`, `signal`, or `last_used`).
    @discardableResult
    public func setDefaultTransport(_ mode: DefaultTransport, for unifiedId: String) async throws -> ContactLink? {
        guard let engine else {
            throw PeelError(String(localized: "the account is closed.", table: "Shared"))
        }
        let updated = try engine.storage.setDefaultTransport(mode, for: unifiedId)
        signal.contactLinks = (try? engine.storage.contactLinks()) ?? signal.contactLinks
        Task { _ = try? await engine.syncPreferences() }
        return updated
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
        return signal.activeTransport(for: chat, in: composer, messages: messages)
    }

    /// Whether Sphinx-only controls (send sats, boosts, paid attachments) should
    /// be shown in `composer`. Hidden whenever sending via Signal.
    public func showsSphinxControls(for composer: ComposerID) -> Bool {
        guard let chat = composer.chat else { return false }
        return activeTransport(for: chat, in: composer) == .sphinx
    }

    /// Starts editing a Signal message in `composer`, prefilling its draft.
    public func startEditingSignalMessage(_ message: Message, in composer: ComposerID) {
        guard message.isSignal, message.fromMe, !message.deleted, message.signalTimestamp != nil else { return }
        signal.startEditing(message, in: composer)
        replyTargets[composer] = nil
        drafts[composer] = message.content ?? ""
        composerFocus[composer, default: 0] += 1
    }

    public func cancelEditingSignalMessage(in composer: ComposerID) {
        signal.cancelEditing(in: composer)
        drafts[composer] = nil
    }

    // MARK: - Sending & all-format Signal actions

    func sendSignal(
        text: String,
        files: [URL],
        reply: Message?,
        chat: String,
        composer: ComposerID
    ) async -> Bool {
        guard let signalEngine = signal.engine else {
            conversationNotices[chat] = String(localized: "Signal is not connected. Link Signal in Connections first.", table: "Shared")
            return false
        }
        let link = contactLink(for: chat)
        let targetChatId = TransportRouter.targetChatId(for: chat, link: link, transport: .signal)
        let quote: SignalQuote? = reply.flatMap { parent in
            guard parent.isSignal, let ts = parent.signalTimestamp else { return nil }
            let author = parent.fromMe ? signal.status.account : (parent.senderDetails.alias ?? SignalChatID.identifier(from: parent.chat))
            return SignalQuote(id: ts, author: author, text: parent.content)
        }
        defer { signal.clearComposerOverride(for: composer) }

        if files.isEmpty {
            do {
                _ = try await signalEngine.sendText(text, in: targetChatId, quote: quote)
                sent(in: chat)
                return true
            } catch {
                conversationNotices[chat] = PeelError.noted(error, couldNot: String(localized: "send via Signal", table: "Shared"))
                replyTargets[composer] = reply
                return false
            }
        }

        var failed: [(file: URL, reason: String)] = []
        var textSent = false
        for (index, file) in files.enumerated() {
            let isLast = index == files.count - 1
            let caption = isLast && !text.isEmpty ? text : nil
            let fileQuote = index == 0 ? quote : nil
            do {
                let data = try Data(contentsOf: file)
                let mimeType = Self.signalMimeType(for: file)
                _ = try await signalEngine.sendAttachment(
                    data: data,
                    mimeType: mimeType,
                    filename: file.lastPathComponent,
                    caption: caption,
                    in: targetChatId,
                    quote: fileQuote
                )
                if IncomingFiles.owns(file) {
                    release(file)
                }
                if isLast { textSent = true }
                sent(in: chat)
            } catch {
                failed.append((file, PeelError.noted(error, couldNot: String(localized: "send \(file.lastPathComponent) via Signal", table: "Shared"))))
            }
        }
        if !failed.isEmpty {
            conversationNotices[chat] = failed.map(\.reason).joined(separator: " ")
            pendingFiles[composer, default: []].insert(contentsOf: failed.map(\.file), at: 0)
            if replyTargets[composer] == nil { replyTargets[composer] = reply }
        }
        return textSent
    }

    func submitSignalEdit(_ text: String, editing message: Message, in composer: ComposerID) async -> Bool {
        guard let chat = composer.chat else { return false }
        let trimmed = text.trimmed
        guard !trimmed.isEmpty, let targetTimestamp = message.signalTimestamp else {
            signal.cancelEditing(in: composer)
            return false
        }
        guard let signalEngine = signal.engine else {
            conversationNotices[chat] = String(localized: "Signal is not connected.", table: "Shared")
            return false
        }
        signal.cancelEditing(in: composer)
        conversationNotices[chat] = nil
        do {
            _ = try await signalEngine.editMessage(targetTimestamp: targetTimestamp, text: trimmed, in: message.chat)
            return true
        } catch {
            conversationNotices[chat] = PeelError.noted(error, couldNot: String(localized: "edit message", table: "Shared"))
            return false
        }
    }

    public func sendSignalReaction(emoji: String, to message: Message, remove: Bool = false) async {
        guard message.isSignal, let targetTimestamp = message.signalTimestamp else { return }
        guard let signalEngine = signal.engine else {
            conversationNotices[message.chat] = String(localized: "Signal is not connected.", table: "Shared")
            return
        }
        let targetAuthor: String
        if message.fromMe {
            targetAuthor = signal.status.aci ?? signal.status.account ?? "me"
        } else {
            targetAuthor = SignalChatID.identifier(from: message.chat) ?? message.senderDetails.alias ?? ""
        }
        do {
            try await signalEngine.sendReaction(
                emoji: emoji,
                targetAuthor: targetAuthor,
                targetTimestamp: targetTimestamp,
                remove: remove,
                in: message.chat
            )
        } catch {
            conversationNotices[message.chat] = PeelError.noted(error, couldNot: String(localized: "react", table: "Shared"))
        }
    }

    public func deleteSignalMessage(_ message: Message) async {
        guard message.isSignal, let targetTimestamp = message.signalTimestamp else { return }
        guard let signalEngine = signal.engine else {
            conversationNotices[message.chat] = String(localized: "Signal is not connected.", table: "Shared")
            return
        }
        do {
            _ = try await signalEngine.deleteMessage(targetTimestamp: targetTimestamp, in: message.chat)
        } catch {
            conversationNotices[message.chat] = PeelError.noted(error, couldNot: String(localized: "delete message", table: "Shared"))
        }
    }

    public func sendSignalSticker(_ sticker: SignalSticker, in chat: String) async {
        guard let signalEngine = signal.engine else {
            conversationNotices[chat] = String(localized: "Signal is not connected.", table: "Shared")
            return
        }
        let targetChatId = TransportRouter.targetChatId(for: chat, link: contactLink(for: chat), transport: .signal)
        do {
            _ = try await signalEngine.sendSticker(sticker, in: targetChatId)
            sent(in: chat)
        } catch {
            conversationNotices[chat] = PeelError.noted(error, couldNot: String(localized: "send sticker", table: "Shared"))
        }
    }

    func markSignalRead(_ signalChatId: String) async {
        guard SignalChatID.isSignal(signalChatId) else { return }
        if let signalEngine = signal.engine {
            try? await signalEngine.markRead(chatId: signalChatId)
        } else if let storage = engine?.storage {
            _ = try? storage.markSignalChatRead(chatId: signalChatId)
        }
    }

    /// Downloads (or returns cached) Signal attachment as `DownloadedAttachment`
    /// so existing image, video, voice, and file tiles render it uniformly.
    func downloadSignalAttachment(_ message: Message) async throws -> DownloadedAttachment {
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
            throw PeelError(String(localized: "Signal attachment is missing its ID.", table: "Shared"))
        }
        guard let signalEngine = signal.engine else {
            throw PeelError(String(localized: "Signal is not connected.", table: "Shared"))
        }
        let url = try await signalEngine.downloadAttachment(id: attachmentID, forMessageID: message.id)
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(first?.size ?? message.fileSize ?? 0)
        return DownloadedAttachment(file: url, kind: kind, fileName: fileName, size: size, cached: false)
    }

    /// Determines a MIME type for any local file sent over Signal.
    public static func signalMimeType(for url: URL) -> String {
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
