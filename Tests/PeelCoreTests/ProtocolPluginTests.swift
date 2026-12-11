import Foundation
import Synchronization
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// Unit tests for the PeelCore messaging plugin contract (`MessagingPlugin.swift`),
/// `ProtocolRegistry` lazy activation/teardown, and `peel.enabled_protocols` sync.
struct ProtocolPluginTests {
    let profile = TempProfile()

    /// Lightweight test double for `MessagingPlugin` tracking lifecycle calls.
    actor FakePlugin: MessagingPlugin {
        let descriptor: MessagingPluginDescriptor
        private(set) var activateCount = 0
        private(set) var deactivateCount = 0
        private(set) var wipeCount = 0
        private var shouldFailActivate: Bool

        init(descriptor: MessagingPluginDescriptor, shouldFailActivate: Bool = false) {
            self.descriptor = descriptor
            self.shouldFailActivate = shouldFailActivate
        }

        func activate(context: MessagingPluginContext) async throws {
            activateCount += 1
            if shouldFailActivate {
                throw PeelError("simulated activation failure for \(descriptor.id.rawValue)")
            }
        }

        func deactivate() async {
            deactivateCount += 1
        }

        func deactivateAndWipe() async throws {
            wipeCount += 1
        }
    }

    // MARK: - Protocol ID & Transport Mapping

    @Test func protocolIDMapsCleanlyToMessageTransport() {
        #expect(MessagingProtocolID.signal.transport == .signal)
        #expect(MessagingProtocolID.nostr.transport == .nostr)
        #expect(MessagingProtocolID(transport: .sphinx) == nil)
        #expect(MessagingProtocolID(transport: .signal) == .signal)
        #expect(MessagingProtocolID(transport: .nostr) == .nostr)
    }

    // MARK: - EnabledProtocols Preference & Sync

    @Test func enabledProtocolsDefaultsEmptyAndRoundTripsThroughPreferences() throws {
        let storage = try profile.storage()
        // Default unset state is pure-Sphinx (nil in storage, `.empty` in Engine).
        #expect(try storage.preference(.enabledProtocols) == nil)

        let preference = Preference<EnabledProtocols>.enabledProtocols
        #expect(preference.key == "peel.enabled_protocols")
        #expect(preference.scope == .account)

        let setBoth = EnabledProtocols(protocols: [.signal, .nostr, .signal], updatedAt: 1_796_999_000_000)
        // Deduplicated and canonically sorted by rawValue ("nostr", "signal").
        #expect(setBoth.protocols == [.nostr, .signal])

        let encoded = try preference.write(setBoth)
        #expect(Preferences.isOfficialFixedPoint(encoded))
        #expect(encoded == .string(#"{"protocols":["nostr","signal"],"updatedAt":1796999000000}"#))
        #expect(preference.read(encoded) == setBoth)

        // Forward compatibility: unknown future protocol IDs are ignored without failing decode.
        let futurePayload = JSONValue.string(#"{"protocols":["signal","matrix","nostr"],"updatedAt":1796999000123}"#)
        #expect(preference.read(futurePayload) == EnabledProtocols(protocols: [.nostr, .signal], updatedAt: 1_796_999_000_123))

        // Invalid payloads return nil.
        #expect(preference.read(.string("not json")) == nil)
        #expect(preference.read(.string(#"{"updatedAt":123}"#)) == nil)
        #expect(preference.read(.int(42)) == nil)

        // Storage persistence round-trip.
        try storage.setPreference(.enabledProtocols, setBoth)
        #expect(try storage.preference(.enabledProtocols) == setBoth)

        // Clearing back to empty round-trips cleanly.
        let cleared = setBoth.disabling(.signal).disabling(.nostr)
        #expect(cleared.isEmpty)
        try storage.setPreference(.enabledProtocols, cleared)
        #expect(try storage.preference(.enabledProtocols)?.protocols == [])
    }

    @Test func enabledProtocolsSyncsThroughPreferencesFileMerge() throws {
        let storageA = try profile.storage()
        let profileB = TempProfile()
        let storageB = try profileB.storage()

        let now = Date(timeIntervalSince1970: 1_796_999_000)
        let value = EnabledProtocols(protocols: [.signal], updatedAt: 1_796_999_000_000)
        try storageA.setPreference(.enabledProtocols, value, at: now)

        // Device A merges into an empty account file → uploads peel.enabled_protocols.
        let mergedA = PreferencesFile().merged(with: try storageA.preferenceRows(), keys: Preferences.synced)
        #expect(mergedA.uploads.contains(PreferenceID(key: "peel.enabled_protocols", identifier: Preferences.accountWide)))

        // Device B merges the file from Device A → applies peel.enabled_protocols.
        let mergedB = mergedA.file.merged(with: try storageB.preferenceRows(), keys: Preferences.synced)
        let applied = try storageB.applyPreferences(mergedB.apply)
        #expect(applied == 1)
        #expect(try storageB.preference(.enabledProtocols) == value)
    }

    @Test func engineEnableDisableAndUpgradeMigration() async throws {
        let storage = try registeredStorage(profile)
        try await withTestEngine(storage, on: goneTransport()) { engine in
            // Fresh account starts pure-Sphinx.
            #expect(try await engine.enabledProtocols() == .empty)

            // Upgrade migration seeds already-linked protocols once when unset.
            let migrated = try await engine.migrateExistingProtocolsIfNeeded(hasLinkedSignal: true, hasConnectedNostr: false)
            #expect(migrated.protocols == [.signal])
            #expect(try await engine.enabledProtocols().protocols == [.signal])

            // Subsequent migration call respects the stored preference and does not overwrite it.
            let second = try await engine.migrateExistingProtocolsIfNeeded(hasLinkedSignal: true, hasConnectedNostr: true)
            #expect(second.protocols == [.signal])

            // Explicit enable & disable.
            let withNostr = try await engine.enableProtocol(.nostr)
            #expect(withNostr.protocols == [.nostr, .signal])

            let withoutSignal = try await engine.disableProtocol(.signal)
            #expect(withoutSignal.protocols == [.nostr])

            let emptyAgain = try await engine.disableProtocol(.nostr)
            #expect(emptyAgain.protocols.isEmpty)

            // Once explicitly cleared to [], upgrade migration must not re-enable.
            let afterClear = try await engine.migrateExistingProtocolsIfNeeded(hasLinkedSignal: true, hasConnectedNostr: true)
            #expect(afterClear.protocols.isEmpty)
        }
    }

    // MARK: - ProtocolRegistry Lazy Activation & Wipe-on-Remove

    @Test func registryDoesNotInstantiatePluginsWhenDisabled() async throws {
        let storage = try profile.storage()
        let context = MessagingPluginContext(storage: storage)
        let registry = ProtocolRegistry()

        let signalCreations = Mutex(0)
        let nostrCreations = Mutex(0)

        await registry.register(descriptor: .signal) {
            signalCreations.withLock { $0 += 1 }
            return FakePlugin(descriptor: .signal)
        }
        await registry.register(descriptor: .nostr) {
            nostrCreations.withLock { $0 += 1 }
            return FakePlugin(descriptor: .nostr)
        }

        // Reading available descriptors carries zero instantiation cost.
        let descriptors = await registry.availableDescriptors
        #expect(descriptors.map(\.id) == [.nostr, .signal])
        #expect(signalCreations.withLock { $0 } == 0)
        #expect(nostrCreations.withLock { $0 } == 0)

        // Reconciling with empty enabled set instantiates nothing.
        try await registry.reconcile(enabled: [], context: context)
        #expect(await registry.activeProtocolIDs.isEmpty)
        #expect(signalCreations.withLock { $0 } == 0)
        #expect(nostrCreations.withLock { $0 } == 0)
    }

    @Test func registryActivatesLazilyAndWipesOnRemoval() async throws {
        let storage = try profile.storage()
        let context = MessagingPluginContext(storage: storage)
        let registry = ProtocolRegistry()

        let signalCreations = Mutex(0)
        let nostrCreations = Mutex(0)
        let signalPlugin = FakePlugin(descriptor: .signal)
        let nostrPlugin = FakePlugin(descriptor: .nostr)

        await registry.register(descriptor: .signal) {
            signalCreations.withLock { $0 += 1 }
            return signalPlugin
        }
        await registry.register(descriptor: .nostr) {
            nostrCreations.withLock { $0 += 1 }
            return nostrPlugin
        }

        // Enable Signal only: Signal instantiates & activates; Nostr stays untouched.
        try await registry.reconcile(enabled: [.signal], context: context)
        #expect(await registry.activeProtocolIDs == [.signal])
        #expect(signalCreations.withLock { $0 } == 1)
        #expect(nostrCreations.withLock { $0 } == 0)
        #expect(await signalPlugin.activateCount == 1)

        // Reconciling again with [.signal] is idempotent (no second instantiation).
        try await registry.reconcile(enabled: [.signal], context: context)
        #expect(signalCreations.withLock { $0 } == 1)
        #expect(await signalPlugin.activateCount == 1)

        // Switch enabled set to [.nostr]: Signal is deactivated+wiped, Nostr is activated.
        try await registry.reconcile(enabled: [.nostr], context: context)
        #expect(await registry.activeProtocolIDs == [.nostr])
        #expect(await signalPlugin.wipeCount == 1)
        #expect(await signalPlugin.deactivateCount == 0)
        #expect(nostrCreations.withLock { $0 } == 1)
        #expect(await nostrPlugin.activateCount == 1)

        // App shutdown (`deactivateAll`) stops active plugins without wiping data.
        await registry.deactivateAll()
        #expect(await registry.activeProtocolIDs.isEmpty)
        #expect(await nostrPlugin.deactivateCount == 1)
        #expect(await nostrPlugin.wipeCount == 0)
    }

    @Test func registryDoesNotRetainPluginWhenActivationFails() async throws {
        let storage = try profile.storage()
        let context = MessagingPluginContext(storage: storage)
        let registry = ProtocolRegistry()

        await registry.register(descriptor: .signal) {
            FakePlugin(descriptor: .signal, shouldFailActivate: true)
        }

        await #expect(throws: PeelError.self) {
            try await registry.activate(.signal, context: context)
        }
        #expect(await registry.isActive(.signal) == false)
        #expect(await registry.activePlugin(for: .signal) == nil)
    }

    @Test func conversationsAndSearchFilterDisabledTransports() async throws {
        let storage = try profile.storage()
        let sphinxAlice = "02" + String(repeating: "a", count: 64)
        let signalAlice = "signal:dm:11111111-2222-3333-4444-555555555555"
        let signalBob = "signal:dm:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        let nostrAlice = NostrChatID.dm(String(repeating: "b", count: 64))
        let nostrCarol = NostrChatID.dm(String(repeating: "c", count: 64))

        _ = try storage.apply(Storage.Commit(
            contacts: [(sphinxAlice, true)],
            messages: [(.fixture(uuid: "sp-1", serverIndex: 1, chat: sphinxAlice, fromMe: false, content: "aurora sphinx note", timestamp: 1_000), false, nil)]
        ))
        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")

        try storage.writeDatabase { db in
            try db.execute(sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Alice Signal', 1, 0, 'signal')", arguments: [signalAlice])
            try db.execute(sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Bob Signal', 1, 0, 'signal')", arguments: [signalBob])
            try db.execute(sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Alice Nostr', 1, 0, 'nostr')", arguments: [nostrAlice])
            try db.execute(sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Carol Nostr', 1, 0, 'nostr')", arguments: [nostrCarol])

            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, noWords, isControl, transport, signalTimestamp) VALUES ('sg-1', 1, ?, ?, 0, 'aurora signal note', 2000, 0, 0, 'signal', 2000)",
                arguments: [MessageType.text, signalAlice]
            )
            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, noWords, isControl, transport, signalTimestamp) VALUES ('sg-2', 2, ?, ?, 0, 'aurora bob signal', 2500, 0, 0, 'signal', 2500)",
                arguments: [MessageType.text, signalBob]
            )
            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, noWords, isControl, transport, nostrEventId) VALUES ('no-1', 1, ?, ?, 0, 'aurora nostr note', 3000, 0, 0, 'nostr', ?)",
                arguments: [MessageType.text, nostrAlice, String(repeating: "1", count: 64)]
            )
            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, noWords, isControl, transport, nostrEventId) VALUES ('no-2', 2, ?, ?, 0, 'aurora carol nostr', 3500, 0, 0, 'nostr', ?)",
                arguments: [MessageType.text, nostrCarol, String(repeating: "2", count: 64)]
            )
        }
        _ = try storage.linkContact(sphinxPubkey: sphinxAlice, signalChatId: signalAlice, nostrChatId: nostrAlice)

        // Pure Sphinx (no optional protocols enabled): hides standalone Signal/Nostr chats and linked endpoints.
        let sphinxOnly = try #require(try await first(storage.conversations(enabledTransports: EnabledProtocols.empty.allowedTransports)))
        #expect(sphinxOnly.map(\.chat) == [sphinxAlice])
        #expect(sphinxOnly[0].linkedSignalChatId == nil)
        #expect(sphinxOnly[0].linkedNostrChatId == nil)
        #expect(sphinxOnly[0].lastContent == "aurora sphinx note")

        let sphinxSearch = try await storage.searchMessages(
            MessageQuery("aurora"),
            in: nil,
            limit: 20,
            enabledTransports: EnabledProtocols.empty.allowedTransports
        )
        #expect(sphinxSearch.map(\.uuid) == ["sp-1"])

        // With Signal enabled (Nostr still disabled): shows Sphinx + Signal, omits Nostr.
        let signalAllowed = EnabledProtocols(protocols: [.signal]).allowedTransports
        let sphinxAndSignal = try #require(try await first(storage.conversations(enabledTransports: signalAllowed)))
        #expect(Set(sphinxAndSignal.map(\.chat)) == [sphinxAlice, signalBob])
        let mergedAlice = try #require(sphinxAndSignal.first { $0.chat == sphinxAlice })
        #expect(mergedAlice.linkedSignalChatId == signalAlice)
        #expect(mergedAlice.linkedNostrChatId == nil)

        let signalSearch = try await storage.searchMessages(
            MessageQuery("aurora"),
            in: nil,
            limit: 20,
            enabledTransports: signalAllowed
        )
        #expect(Set(signalSearch.compactMap(\.uuid)) == ["sp-1", "sg-1", "sg-2"])
    }

    @Test func wipeTransportDataDowngradesThreeWayLinkAndRemovesCursorAndMedia() async throws {
        let storage = try profile.storage()
        let sphinxAlice = "02" + String(repeating: "a", count: 64)
        let signalAlice = "signal:dm:11111111-2222-3333-4444-555555555555"
        let nostrAlice = NostrChatID.dm(String(repeating: "b", count: 64))

        try storage.upsertContact(pubkey: sphinxAlice, alias: "Alice")
        try storage.writeDatabase { db in
            try db.execute(sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Alice Signal', 1, 0, 'signal')", arguments: [signalAlice])
            try db.execute(sql: "INSERT INTO contact (pubkey, alias, ready, isNew, transport) VALUES (?, 'Alice Nostr', 1, 0, 'nostr')", arguments: [nostrAlice])
            try db.execute(
                sql: "INSERT INTO message (uuid, serverIndex, type, chat, fromMe, content, timestamp, noWords, isControl, transport, signalTimestamp) VALUES ('sg-wipe', 1, ?, ?, 0, 'wipe me', 2000, 0, 0, 'signal', 2000)",
                arguments: [MessageType.text, signalAlice]
            )
            try db.execute(
                sql: "INSERT INTO chatState (chat, lastRead, readPending, transport) VALUES (?, 1, 0, 'signal')",
                arguments: [signalAlice]
            )
        }
        try storage.set("99", for: .signalCursor)
        _ = try storage.linkContact(
            sphinxPubkey: sphinxAlice,
            signalChatId: signalAlice,
            nostrChatId: nostrAlice,
            defaultTransport: .signal
        )
        let mediaDir = storage.storageDirectory.appending(path: "signal_media")
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: mediaDir.appending(path: "file1"))

        let report = try storage.wipeTransportData(for: .signal)
        #expect(report.deletedMessages == 1)
        #expect(report.deletedContacts == 1)
        #expect(report.deletedChatStates == 1)
        #expect(report.downgradedLinks == 1)
        #expect(report.removedLinks == 0)
        #expect(report.removedMediaDirectory == true)
        #expect(try storage.value(for: .signalCursor) == nil)
        #expect(!FileManager.default.fileExists(atPath: mediaDir.path))

        // The 3-way link was downgraded to Sphinx + Nostr and its default reset from .signal to .lastUsed.
        let downgraded = try #require(try storage.contactLink(for: sphinxAlice))
        #expect(downgraded.sphinxPubkey == sphinxAlice)
        #expect(downgraded.signalChatId == nil)
        #expect(downgraded.nostrChatId == nostrAlice)
        #expect(downgraded.defaultTransport == .lastUsed)
    }
}
