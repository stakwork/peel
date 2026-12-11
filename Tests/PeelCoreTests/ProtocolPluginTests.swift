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
}
