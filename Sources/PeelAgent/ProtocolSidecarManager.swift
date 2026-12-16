import Foundation
import PeelCore

/// Loopback connection details for a running Mac protocol sidecar (`SignalSidecar` or
/// `NostrSidecar`). Never exposes its Bearer token in descriptions or mirrors.
public struct ProtocolSidecarServer: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let base: URL
    public let token: String

    public init(base: URL, token: String) {
        self.base = base
        self.token = token
    }

    public var description: String { base.absoluteString }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["base": base], displayStyle: .struct) }
}

/// Lifecycle interface shared by Mac local messaging protocol sidecars so
/// `ProtocolSidecarManager` can start, stop, and wipe them lazily without coupling
/// to concrete sidecar implementations.
@MainActor
public protocol ManagedProtocolSidecar: AnyObject {
    var currentServer: ProtocolSidecarServer? { get }
    func startSidecar() async throws -> ProtocolSidecarServer
    func stopSidecar(quietly: Bool)
    func stopAndWipeSidecar() throws
}

extension SignalSidecar: ManagedProtocolSidecar {
    public var currentServer: ProtocolSidecarServer? {
        server.map { ProtocolSidecarServer(base: $0.base, token: $0.token) }
    }

    public func startSidecar() async throws -> ProtocolSidecarServer {
        let started = try await start()
        return ProtocolSidecarServer(base: started.base, token: started.token)
    }

    public func stopSidecar(quietly: Bool) {
        stop(quietly: quietly)
    }

    public func stopAndWipeSidecar() throws {
        try stopAndWipe(quietly: false)
    }
}

extension NostrSidecar: ManagedProtocolSidecar {
    public var currentServer: ProtocolSidecarServer? {
        server.map { ProtocolSidecarServer(base: $0.base, token: $0.token) }
    }

    public func startSidecar() async throws -> ProtocolSidecarServer {
        let started = try await start()
        return ProtocolSidecarServer(base: started.base, token: started.token)
    }

    public func stopSidecar(quietly: Bool) {
        stop(quietly: quietly)
    }

    public func stopAndWipeSidecar() throws {
        try stopAndWipe(quietly: false)
    }
}

/// Manages lazy start and stop+wipe lifecycle for Mac local messaging protocol sidecars
/// (`SignalSidecar`, `NostrSidecar`), driven by `EnabledProtocols` (plan.md Item 1).
///
/// Zero-overhead invariant: no sidecar is constructed or launched unless its
/// `MessagingProtocolID` is enabled. Removing a protocol stops its sidecar immediately
/// and wipes its local data folder (keys, event log, cached media) per `d3 = b`.
@MainActor
public final class ProtocolSidecarManager {
    public struct Entry {
        public let factory: @MainActor () -> (any ManagedProtocolSidecar)?
        public let wipeOnDisk: () throws -> Void

        public init(
            factory: @escaping @MainActor () -> (any ManagedProtocolSidecar)?,
            wipeOnDisk: @escaping () throws -> Void = {}
        ) {
            self.factory = factory
            self.wipeOnDisk = wipeOnDisk
        }
    }

    private let entries: [MessagingProtocolID: Entry]
    private var instances: [MessagingProtocolID: any ManagedProtocolSidecar] = [:]
    private var servers: [MessagingProtocolID: ProtocolSidecarServer] = [:]

    /// Called whenever a sidecar starts, stops, or is wiped.
    public var onChange: (() -> Void)?

    public init(entries: [MessagingProtocolID: Entry]) {
        self.entries = entries
    }

    /// Standard Mac configuration wiring lazy factories for `SignalSidecar` and `NostrSidecar`
    /// under `profile`'s data folders. Neither sidecar is instantiated until enabled.
    public convenience init(bundle: Bundle = .main, profile: Profile) {
        let signalData = SignalSidecar.dataFolder(for: profile)
        let nostrData = NostrSidecar.dataFolder(for: profile)
        self.init(entries: [
            .signal: Entry(
                factory: { SignalSidecar(in: bundle, data: signalData) },
                wipeOnDisk: { try SignalSidecar.erase(data: signalData) }
            ),
            .nostr: Entry(
                factory: { NostrSidecar(in: bundle, data: nostrData) },
                wipeOnDisk: { try NostrSidecar.erase(data: nostrData) }
            ),
        ])
    }

    /// Protocol IDs that currently have a running sidecar.
    public var runningProtocols: Set<MessagingProtocolID> {
        Set(servers.keys)
    }

    /// The running loopback server for `id`, or `nil` when disabled or not started.
    public func server(for id: MessagingProtocolID) -> ProtocolSidecarServer? {
        servers[id]
    }

    /// Whether a sidecar instance is currently running for `id`.
    public func isRunning(_ id: MessagingProtocolID) -> Bool {
        servers[id] != nil
    }

    /// Starts the sidecar for `id` only if `enabled` contains `id`.
    /// Returns `nil` with zero instantiation when `id` is disabled or unavailable in the bundle.
    @discardableResult
    public func startIfEnabled(_ id: MessagingProtocolID, enabled: EnabledProtocols) async throws -> ProtocolSidecarServer? {
        guard enabled.contains(id) else { return nil }
        if let running = servers[id] { return running }
        guard let entry = entries[id] else { return nil }

        let sidecar: any ManagedProtocolSidecar
        if let existing = instances[id] {
            sidecar = existing
        } else {
            guard let created = entry.factory() else { return nil }
            instances[id] = created
            sidecar = created
        }

        do {
            let started = try await sidecar.startSidecar()
            servers[id] = started
            onChange?()
            return started
        } catch {
            instances.removeValue(forKey: id)
            servers.removeValue(forKey: id)
            throw error
        }
    }

    /// Stops the sidecar for `id` (if running) and wipes its local data folder on disk.
    public func stopAndWipe(_ id: MessagingProtocolID) throws {
        let hadServer = servers.removeValue(forKey: id) != nil
        if let sidecar = instances.removeValue(forKey: id) {
            try sidecar.stopAndWipeSidecar()
        } else if let entry = entries[id] {
            try entry.wipeOnDisk()
        }
        if hadServer {
            onChange?()
        }
    }

    /// Reconciles running sidecars against `enabled`:
    /// - Stops and wipes any running sidecar whose protocol is no longer in `enabled`.
    /// - Lazily starts any registered sidecar whose protocol is in `enabled`.
    /// - Never instantiates sidecars for disabled protocols.
    public func reconcile(enabled: EnabledProtocols) async throws {
        let toStop = Set(instances.keys).union(servers.keys)
            .filter { !enabled.contains($0) }
            .sorted()
        for id in toStop {
            try stopAndWipe(id)
        }
        for id in enabled.protocols where entries[id] != nil && servers[id] == nil {
            _ = try await startIfEnabled(id, enabled: enabled)
        }
    }

    /// Stops all running sidecars without wiping on-disk data (e.g. app quit or move to Peel Home).
    public func stopAll(quietly: Bool = false) {
        let hadAny = !servers.isEmpty
        for (_, sidecar) in instances {
            sidecar.stopSidecar(quietly: quietly)
        }
        instances.removeAll()
        servers.removeAll()
        if hadAny && !quietly {
            onChange?()
        }
    }
}
