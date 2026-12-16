import Foundation
import Testing
@testable import PeelCore
@testable import PeelNostr
@testable import PeelTestSupport
@testable import PeelUI

/// Unit tests for Item 3 (Mac & iPhone Nostr UI model layer in `PeelUI`):
/// - Nostr logo visibility on Nostr-only contacts, NIP-17 private group DMs, and NIP-29 relay groups
/// - 2-way and 3-way merged-contact timeline ordering, run splitting across transports, and per-message Nostr/Signal badges
/// - `last_used` default routing switching automatically across Sphinx, Signal, and Nostr
/// - Per-message composer override and disabling Sphinx-only boosts on Nostr
/// - Key/seed, NIP-46 bunker/QR, relay/Blossom config, NIP-29 group browse/join/leave, and logout lifecycle via `NostrStore`
/// - All-format rendering helpers (NIP-30 custom emojis, reactions, deletes, attachments)
@MainActor
struct NostrUITests {
    nonisolated private static let aliceHex = String(repeating: "a", count: 64)
    nonisolated private static let bobHex = String(repeating: "b", count: 64)
    nonisolated private static let carolHex = String(repeating: "c", count: 64)
    nonisolated private static let myHex = String(repeating: "f", count: 64)

    private actor MockNostrRelay: NostrRelayTransport {
        var connected = false
        var pubkey: String? = NostrUITests.myHex
        var npub: String? = "npub1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqtest"
        var mode: String? = "local"
        var relays: [String] = ["wss://relay.damus.io", "wss://nos.lol"]
        var blossomServers: [String] = ["https://blossom.primal.net"]
        var bunkerUri = "nostrconnect://abcdef?relay=wss%3A%2F%2Frelay.nsec.app"
        var chats: [NostrChatSummary] = []
        var nip29Groups: [NostrNip29Group] = [
            NostrNip29Group(
                chatId: NostrChatID.nip29(relayHost: "groups.0xchat.com", groupId: "bitcoin"),
                groupId: "bitcoin",
                relay: "wss://groups.0xchat.com",
                relayHost: "groups.0xchat.com",
                name: "Bitcoin Builders",
                about: "Private NIP-29 group"
            ),
        ]
        var joinedGroupIds: [String] = []
        var leftChatIds: [String] = []
        var logoutCount = 0
        var nextSeq: Int64 = 1

        func setConnected(_ value: Bool, mode: String = "local") {
            self.connected = value
            self.mode = value ? mode : nil
        }

        func authWithKey(nsec: String?, hex: String?, mnemonic: String?, generate: Bool) async throws -> NostrKeyAuthResult {
            connected = true
            mode = "local"
            return NostrKeyAuthResult(connected: true, pubkey: pubkey!, npub: npub!, mode: "local")
        }

        func authWithBunker(uri: String?, startQr: Bool, relays: [String]?, name: String?) async throws -> NostrBunkerAuthResult {
            if startQr {
                return NostrBunkerAuthResult(connected: false, nostrConnectUri: bunkerUri, mode: "nip46")
            }
            connected = true
            mode = "nip46"
            return NostrBunkerAuthResult(connected: true, pubkey: pubkey, npub: npub, mode: "nip46")
        }

        func authStatus() async throws -> NostrAuthStatus {
            NostrAuthStatus(
                connected: connected,
                pubkey: connected ? pubkey : nil,
                npub: connected ? npub : nil,
                mode: connected ? mode : nil,
                relays: relays,
                blossomServers: blossomServers,
                error: nil
            )
        }

        func logout() async throws {
            connected = false
            mode = nil
            logoutCount += 1
        }

        func updateConfig(relays: [String]?, blossomServers: [String]?) async throws -> NostrConfigResult {
            if let relays { self.relays = relays }
            if let blossomServers { self.blossomServers = blossomServers }
            return NostrConfigResult(relays: self.relays, blossomServers: self.blossomServers)
        }

        func listChats() async throws -> [NostrChatSummary] { chats }

        func fetchEvents(after seq: Int64, limit: Int) async throws -> NostrEventsPage {
            NostrEventsPage(events: [], nextSeq: seq, hasMore: false)
        }

        func listNip29Groups(relay: String) async throws -> NostrNip29GroupList {
            NostrNip29GroupList(
                relay: relay,
                relayHost: NostrChatID.normalizeRelayHost(relay) ?? relay,
                groups: nip29Groups
            )
        }

        func joinNip29Group(relay: String, groupId: String, inviteCode: String?, name: String?) async throws -> NostrNip29JoinResult {
            joinedGroupIds.append(groupId)
            let host = NostrChatID.normalizeRelayHost(relay) ?? "groups.0xchat.com"
            let chatId = NostrChatID.nip29(relayHost: host, groupId: groupId)
            let group = NostrNip29Group(
                chatId: chatId,
                groupId: groupId,
                relay: relay,
                relayHost: host,
                name: name ?? groupId,
                joinedAt: 1_700_000_000_000
            )
            return NostrNip29JoinResult(ok: true, chatId: chatId, group: group, eventId: String(repeating: "1", count: 64))
        }

        func leaveNip29Group(chatId: String) async throws -> NostrNip29LeaveResult {
            leftChatIds.append(chatId)
            return NostrNip29LeaveResult(ok: true, chatId: chatId, eventId: String(repeating: "2", count: 64))
        }

        func sendMessage(
            chatId: String?,
            participants: [String]?,
            subject: String?,
            text: String?,
            replyTo: String?,
            attachments: [String],
            customEmojis: [NostrCustomEmoji],
            legacyNip04Fallback: Bool
        ) async throws -> NostrSendResult {
            let seq = nextSeq
            nextSeq += 1
            return NostrSendResult(
                ok: true,
                eventId: String(repeating: "3", count: 64),
                chatId: chatId ?? NostrChatID.dm(NostrUITests.aliceHex),
                protocol: "nip17",
                seq: seq
            )
        }

        func sendReaction(chatId: String, targetEventId: String, emoji: String, targetPubkey: String?) async throws -> NostrActionResult {
            let seq = nextSeq
            nextSeq += 1
            return NostrActionResult(ok: true, eventId: String(repeating: "4", count: 64), seq: seq)
        }

        func deleteMessage(chatId: String, targetEventId: String) async throws -> NostrActionResult {
            let seq = nextSeq
            nextSeq += 1
            return NostrActionResult(ok: true, eventId: String(repeating: "5", count: 64), seq: seq)
        }

        func uploadAttachment(data: Data, mimeType: String, filename: String?) async throws -> NostrUploadedAttachment {
            NostrUploadedAttachment(
                id: "nostr_att_123",
                url: "https://blossom.primal.net/abc",
                mimeType: mimeType,
                size: Int64(data.count),
                sha256: String(repeating: "9", count: 64),
                filename: filename
            )
        }

        func downloadAttachment(id: String) async throws -> (data: Data, mimeType: String?, filename: String?) {
            (Data([0x01, 0x02, 0x03]), "image/jpeg", "photo.jpg")
        }

        func openStream(after seq: Int64) async throws -> AsyncThrowingStream<NostrStreamFrame, any Error> {
            AsyncThrowingStream { continuation in
                continuation.finish()
            }
        }
    }

    private func makeMessage(
        id: Int64,
        chat: String,
        fromMe: Bool,
        timestamp: Int64,
        text: String,
        transport: MessageTransport,
        nostrEventId: String? = nil,
        customEmojis: [NostrCustomEmoji] = []
    ) -> Message {
        var msg = Message.fixture(
            uuid: "msg-\(id)",
            serverIndex: id,
            chat: chat,
            fromMe: fromMe,
            content: text,
            timestamp: timestamp
        )
        msg.id = id
        msg.transport = transport.rawValue
        if transport == .signal {
            msg.signalTimestamp = timestamp
        }
        if transport == .nostr {
            msg.nostrEventId = nostrEventId ?? String(repeating: "e", count: 64)
            if !customEmojis.isEmpty,
               let data = try? JSONEncoder().encode(customEmojis) {
                msg.stickerJSON = String(decoding: data, as: UTF8.self)
            }
        }
        return msg
    }

    @Test func nostrLogoVisibilityOnNostrContactsGroupsAndMergedChats() throws {
        let nostrDM = Conversation(
            chat: NostrChatID.dm(Self.aliceHex), alias: "Alice Nostr", photoURL: nil, isTribe: false,
            lastContent: "gm", lastTimestamp: 1_000, lastFromMe: false,
            transport: MessageTransport.nostr.rawValue
        )
        let privateGroupId = try #require(NostrChatID.privateGroup(participants: [Self.aliceHex, Self.bobHex, Self.myHex]))
        let nostrPrivateGroup = Conversation(
            chat: privateGroupId, alias: "Nostr Crew", photoURL: nil, isTribe: false,
            lastContent: "Welcome", lastTimestamp: 2_000, lastFromMe: false,
            transport: MessageTransport.nostr.rawValue
        )
        let nostrNip29 = Conversation(
            chat: NostrChatID.nip29(relayHost: "groups.0xchat.com", groupId: "bitcoin"),
            alias: "Bitcoin Builders", photoURL: nil, isTribe: false,
            lastContent: "Ship it", lastTimestamp: 3_000, lastFromMe: false,
            transport: MessageTransport.nostr.rawValue
        )
        let merged3Way = Conversation(
            chat: keyG, alias: "Alice", photoURL: nil, isTribe: false,
            lastContent: "Sent via Nostr", lastTimestamp: 4_000, lastFromMe: false,
            transport: MessageTransport.sphinx.rawValue,
            linkedSignalChatId: SignalChatID.dm("aci-alice"),
            linkedNostrChatId: NostrChatID.dm(Self.aliceHex),
            lastTransport: MessageTransport.nostr.rawValue
        )

        #expect(nostrDM.isNostr && !nostrDM.isNostrGroup && !nostrDM.isNostrNip29 && !nostrDM.isMerged)
        #expect(nostrPrivateGroup.isNostr && nostrPrivateGroup.isNostrGroup && !nostrPrivateGroup.isNostrNip29)
        #expect(nostrNip29.isNostr && nostrNip29.isNostrGroup && nostrNip29.isNostrNip29)
        #expect(!merged3Way.isNostr && merged3Way.isMerged && merged3Way.lastMessageTransport == .nostr)
    }

    @Test func threeTransportMergedTimelineSplitsRunsAndDisablesBoostOnNostr() {
        let signalChat = SignalChatID.dm("aci-alice")
        let nostrChat = NostrChatID.dm(Self.aliceHex)
        let me = Sender(alias: "Me", hue: PersonHue(pubkey: "me", alias: "Me", inTribe: false), isMe: true)
        let them = Sender(alias: "Alice", hue: PersonHue(pubkey: keyG, alias: "Alice", inTribe: false))
        let people = ChatRow.People(me: me, contact: them)

        let customEmoji = NostrCustomEmoji(shortcode: "ostrich", url: "https://cdn.example.com/ostrich.png")
        let m1 = makeMessage(id: 1, chat: keyG, fromMe: false, timestamp: 1_000, text: "Peel msg", transport: .sphinx)
        let m2 = makeMessage(id: 2, chat: nostrChat, fromMe: false, timestamp: 2_000, text: "Nostr msg :ostrich:", transport: .nostr, customEmojis: [customEmoji])
        let m3 = makeMessage(id: 3, chat: nostrChat, fromMe: false, timestamp: 2_500, text: "Second Nostr msg", transport: .nostr)
        let m4 = makeMessage(id: 4, chat: signalChat, fromMe: false, timestamp: 3_000, text: "Signal msg", transport: .signal)

        let rows = ChatRow.rows([m1, m2, m3, m4], parents: [:], inTribe: false, people: people)
        #expect(rows.count == 4)

        // Transport switch Sphinx -> Nostr -> Signal starts a new visual run at every boundary.
        #expect(rows[0].startsRun && rows[0].endsRun)
        #expect(rows[1].startsRun && !rows[1].endsRun)
        #expect(!rows[2].startsRun && rows[2].endsRun)
        #expect(rows[3].startsRun && rows[3].endsRun)

        // Per-message Nostr/Signal flags and disabled boosts on Nostr & Signal rows.
        #expect(!rows[0].isNostr && !rows[0].isSignal)
        #expect(rows[1].isNostr && !rows[1].isSignal && !rows[1].canBoost)
        #expect(rows[1].message.nostrCustomEmojis == [customEmoji])
        #expect(rows[2].isNostr && !rows[2].canBoost)
        #expect(rows[3].isSignal && !rows[3].isNostr && !rows[3].canBoost)
    }

    @Test func lastUsedRoutingSwitchesAcrossThreeTransportsAndRespectsComposerOverride() {
        let store = TransportStore()
        let signalChat = SignalChatID.dm("aci-alice")
        let nostrChat = NostrChatID.dm(Self.aliceHex)
        let link = ContactLink(
            sphinxPubkey: keyG,
            signalChatId: signalChat,
            nostrChatId: nostrChat,
            defaultTransport: .lastUsed
        )
        store.contactLinks = [link]
        let composer = ComposerID.chat(keyG)

        let m1 = makeMessage(id: 1, chat: keyG, fromMe: false, timestamp: 1_000, text: "On Peel", transport: .sphinx)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [m1]) == .sphinx)

        let m2 = makeMessage(id: 2, chat: nostrChat, fromMe: false, timestamp: 2_000, text: "On Nostr", transport: .nostr)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [m1, m2]) == .nostr)

        let m3 = makeMessage(id: 3, chat: signalChat, fromMe: false, timestamp: 3_000, text: "On Signal", transport: .signal)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [m1, m2, m3]) == .signal)

        // Per-message composer override switches to Nostr until cleared.
        store.setComposerOverride(.nostr, for: composer)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [m1, m2, m3]) == .nostr)

        store.clearComposerOverride(for: composer)
        #expect(store.activeTransport(for: keyG, in: composer, messages: [m1, m2, m3]) == .signal)

        // Explicit default transport overrides last_used.
        store.contactLinks = [
            ContactLink(sphinxPubkey: keyG, signalChatId: signalChat, nostrChatId: nostrChat, defaultTransport: .nostr),
        ]
        #expect(store.activeTransport(for: keyG, in: composer, messages: [m1, m2, m3]) == .nostr)
    }

    @Test func nostrMergeCandidateFilteringExcludesLinkedAndGroups() throws {
        let nostrStore = NostrStore()
        let linkedNostr = NostrChatID.dm(Self.aliceHex)
        let freeNostr = NostrChatID.dm(Self.bobHex)
        let privateGroup = try #require(NostrChatID.privateGroup(participants: [Self.aliceHex, Self.bobHex]))
        let nip29Group = NostrChatID.nip29(relayHost: "groups.0xchat.com", groupId: "devs")
        let links = [ContactLink(sphinxPubkey: keyG, nostrChatId: linkedNostr)]

        let conversations = [
            Conversation(chat: keyG, alias: "Alice", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "sphinx"),
            Conversation(chat: linkedNostr, alias: "Alice Nostr", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr"),
            Conversation(chat: freeNostr, alias: "Bob Nostr", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr"),
            Conversation(chat: privateGroup, alias: "Private Group", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr"),
            Conversation(chat: nip29Group, alias: "Devs", photoURL: nil, isTribe: false, lastContent: nil, lastTimestamp: nil, lastFromMe: nil, transport: "nostr"),
        ]

        let candidates = nostrStore.availableNostrContactsToMerge(in: conversations, contactLinks: links)
        #expect(candidates.map(\.chat) == [freeNostr])
    }

    @Test func nostrAuthConfigAndNip29LifecycleThroughNostrStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "nostr-ui-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storage = try Storage(directory: dir)
        let mock = MockNostrRelay()
        let store = NostrStore()

        store.connect(client: mock, source: .localMac(URL(string: "http://127.0.0.1:8096")!), storage: storage)
        #expect(store.source.isConnected)
        #expect(!store.isConnected)

        // Start & cancel NIP-46 QR handshake.
        await store.startBunkerQR(name: "Peel Mac")
        #expect(store.connectingBunker)
        #expect(store.bunkerConnectURI == "nostrconnect://abcdef?relay=wss%3A%2F%2Frelay.nsec.app")
        store.cancelBunkerQR()
        #expect(!store.connectingBunker)
        #expect(store.bunkerConnectURI == nil)

        // Sign in with key generation.
        let signedIn = await store.signInWithKey(generate: true)
        #expect(signedIn)
        #expect(store.isConnected)
        #expect(store.status.pubkey == Self.myHex)
        #expect(store.status.mode == "local")

        // Update relays & Blossom servers.
        let updated = await store.updateConfig(
            relays: ["wss://relay.primal.net"],
            blossomServers: ["https://cdn.satellite.earth"]
        )
        #expect(updated)
        #expect(store.status.relays == ["wss://relay.primal.net"])
        #expect(store.status.blossomServers == ["https://cdn.satellite.earth"])

        // Browse, join, and leave a NIP-29 relay group.
        await store.browseNip29Groups(relay: "wss://groups.0xchat.com")
        #expect(store.discoveredGroups.count == 1)
        #expect(store.discoveredGroups.first?.groupId == "bitcoin")

        let joined = await store.joinNip29Group(relay: "wss://groups.0xchat.com", groupId: "bitcoin", name: "Bitcoin Builders")
        #expect(joined?.chatId == NostrChatID.nip29(relayHost: "groups.0xchat.com", groupId: "bitcoin"))
        #expect(await mock.joinedGroupIds == ["bitcoin"])

        let left = await store.leaveNip29Group(chatId: NostrChatID.nip29(relayHost: "groups.0xchat.com", groupId: "bitcoin"))
        #expect(left)
        #expect(await mock.leftChatIds == [NostrChatID.nip29(relayHost: "groups.0xchat.com", groupId: "bitcoin")])

        // Sign out.
        await store.logout()
        #expect(!store.isConnected)
        #expect(await mock.logoutCount == 1)

        // Sign in with NIP-46 bunker URI.
        let bunkerOK = await store.signInWithBunker(uri: "bunker://\(Self.carolHex)?relay=wss://relay.nsec.app")
        #expect(bunkerOK)
        #expect(store.isConnected)
        #expect(store.status.mode == "nip46")

        store.close()
        #expect(!store.source.isConnected)
    }
}
