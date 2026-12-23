import Foundation

public protocol SphinxSender: Sendable {
    /// Sends a text to a contact (in a thread, with metadata); returns the message's tag.
    func send(_ text: String, to pubkey: String, inThread: String?, metadata: String?) async throws -> String?
}

/// What the bridge reads of a Sphinx message its account sees.
public struct SphinxInbound: Sendable {
    public var chat: String
    public var fromMe: Bool
    public var tag: String?
    public var uuid: String?
    public var threadUUID: String?
    public var replyUUID: String?
    public var content: String?
    public init(chat: String, fromMe: Bool, tag: String? = nil, uuid: String? = nil, threadUUID: String? = nil,
                replyUUID: String? = nil, content: String? = nil) {
        self.chat = chat; self.fromMe = fromMe; self.tag = tag; self.uuid = uuid
        self.threadUUID = threadUUID; self.replyUUID = replyUUID; self.content = content
    }
}

/// How an iMessage is worded and tagged as a Sphinx message.
public enum Rendering {
    public static func text(for message: IMessage, isRoot: Bool) -> String {
        let header = isRoot ? "[iMessage · \(message.chatLabel)]\n" : ""
        return header + (message.isGroup ? "\(message.sender): \(message.text)" : message.text)
    }

    /// `{"peel":{"v":1,"source":{"kind":"imessage",…}}}`, for a client to label the sender.
    public static func metadata(for message: IMessage) -> String? {
        struct Source: Encodable {
            let kind = "imessage"
            let sender: String, chat: String, chatGuid: String, group: Bool, rowid: Int64, sentAt: Int64
        }
        struct Peel: Encodable { let v = 1; let source: Source }
        struct Envelope: Encodable { let peel: Peel }
        let envelope = Envelope(peel: Peel(source: Source(
            sender: message.sender, chat: message.chatLabel, chatGuid: message.chatGUID, group: message.isGroup,
            rowid: message.rowID, sentAt: message.sentAt)))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(envelope)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// The bridge's logic between the Mac's Messages and one Sphinx account,
/// with both ends behind protocols. It logs row numbers, never message text.
public actor Bridge {
    public struct Options: Sendable {
        public var batchSize = 100
        /// Group replies go through `chat id` and are untested on a real Mac: off unless asked.
        public var allowGroupReplies = false
        public init() {}
    }

    public private(set) var state: BridgeState
    private let source: any ChatSource
    private let sphinx: any SphinxSender
    private let messenger: any Messenger
    private let options: Options
    private let persist: @Sendable (BridgeState) throws -> Void
    private let log: @Sendable (String) -> Void
    private var handled: [String] = []

    public init(
        state: BridgeState, source: any ChatSource, sphinx: any SphinxSender, messenger: any Messenger,
        options: Options = Options(), persist: @escaping @Sendable (BridgeState) throws -> Void,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.state = state; self.source = source; self.sphinx = sphinx; self.messenger = messenger
        self.options = options; self.persist = persist; self.log = log
    }

    // MARK: iMessage → Sphinx

    /// Forwards what arrived in Messages since the last poll, oldest first. A
    /// failed send stops the batch and is thrown; the next poll starts there.
    public func pollOnce(now: Date = Date()) async throws {
        guard let recipient = state.allow.recipient else { return }
        if state.cursor.lastRowID == nil {
            state.cursor.start(at: try source.maxRowID())
            try persist(state)
            return
        }
        do {
            while let last = state.cursor.lastRowID {
                let rows = try source.messages(after: last, limit: options.batchSize)
                for row in rows {
                    switch MessageClassifier.classify(row, now: now) {
                    case .wait:
                        try persist(state)
                        return
                    case .skip:
                        break
                    case .deliver(let message):
                        try await forward(message, to: recipient)
                    }
                    state.cursor.advance(to: row.rowID)
                }
                try persist(state)
                if rows.count < options.batchSize { return }
            }
        } catch {
            try? persist(state)
            throw error
        }
    }

    private func forward(_ message: IMessage, to recipient: String) async throws {
        state.threads.update(
            ChatInfo(address: message.address, isGroup: message.isGroup, label: message.chatLabel), for: message.chatGUID)
        let root = state.threads.root(for: message.chatGUID)
        let tag = try await sphinx.send(
            Rendering.text(for: message, isRoot: root == nil), to: recipient, inThread: root,
            metadata: Rendering.metadata(for: message))
        state.threads.forwarded(tag: tag, chat: message.chatGUID)
        log("forwarded row \(message.rowID)")
    }

    // MARK: Sphinx → iMessage

    /// Takes a message the bridge's account saw. Its own are only recorded
    /// (to map threads); anyone else's is ignored unless on the allow-list.
    public func handle(_ message: SphinxInbound) async {
        if message.fromMe {
            state.threads.sent(tag: message.tag, uuid: message.uuid)
            try? persist(state)
            return
        }
        guard state.allow.permits(message.chat) else {
            log("ignored a message from an account that is not paired")
            return
        }
        if let uuid = message.uuid {
            guard !handled.contains(uuid) else { return }
            handled.append(uuid)
            if handled.count > 500 { handled.removeFirst(250) }
        }
        let text = (message.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard let chat = state.threads.chat(thread: message.threadUUID, reply: message.replyUUID),
              let info = state.threads.info(for: chat) else {
            await tell(message.chat, "Reply inside a conversation's thread to send it as an iMessage.")
            return
        }
        if info.isGroup && !options.allowGroupReplies {
            await tell(message.chat, "Replies to group chats are off. This one was not sent.")
            return
        }
        do {
            try await messenger.send(text, to: Destination(address: info.address, isGroup: info.isGroup))
        } catch {
            await tell(message.chat, "Could not send it as an iMessage: \(error)", inThread: message.threadUUID)
        }
    }

    private func tell(_ pubkey: String, _ text: String, inThread: String? = nil) async {
        _ = try? await sphinx.send(text, to: pubkey, inThread: inThread, metadata: nil)
    }
}
