import Darwin
import Foundation
import PeelCore

/// Mac local Nostr sidecar manager: runs `nostr-relay` (`relay.mjs`) on
/// loopback (`127.0.0.1`) for Mac users who haven't moved Peel Home to an
/// always-on box yet (plan.md Item 1).
///
/// Nostr private keys / NIP-46 client keys, event log, and cached attachments
/// live exclusively under `data` (`~/Library/Application Support/Peel/Nostr/`,
/// mode `0700`, excluded from backup) and move seamlessly with `strut move`
/// as the `nostr` sidecar when moving to Peel Home.
@MainActor
public final class NostrSidecar: CustomReflectable {
    /// Never expose tokens in mirrors or logs.
    public nonisolated var customMirror: Mirror { Mirror(self, children: []) }

    /// Where Peel reaches the running local Nostr relay, and the loopback
    /// Bearer token generated in memory for this launch; never printed.
    public struct Server: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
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

    /// The running local Nostr relay; nil until ready and once stopped.
    public private(set) var server: Server?
    /// Called when `server` changes.
    public var onChange: (() -> Void)?

    private let node: URL
    private let relayScript: URL
    private let data: URL

    private var relayProcess: Process?
    private var relayStdin: Pipe?
    private var starting: Task<Server, any Error>?

    static let readyTimeout: Duration = .seconds(15)

    /// Locates bundled Node and `relay.mjs` inside `bundle`.
    public convenience init?(in bundle: Bundle = .main, data: URL) {
        let node = bundle.bundleURL.appending(path: "Contents/Strut/native/node")
        let relay = bundle.bundleURL.appending(path: "Contents/Nostr/relay.mjs")
        self.init(node: node, relayScript: relay, data: data)
    }

    /// Runs `nostr-relay` from explicit paths.
    public init?(node: URL, relayScript: URL, data: URL) {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: node.path),
              fm.isReadableFile(atPath: relayScript.path) else { return nil }
        self.node = node
        self.relayScript = relayScript
        self.data = data
    }

    /// Default Nostr data folder on Mac: `~/Library/Application Support/Peel/Nostr`.
    public nonisolated static let dataFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Peel/Nostr")

    /// Data folder for `profile`: the app account's in Peel's folder, a
    /// development profile's inside its own directory.
    public nonisolated static func dataFolder(for profile: Profile) -> URL {
        switch profile.kind {
        case .app: dataFolder
        case .development: profile.directory.appending(path: "nostr")
        }
    }

    /// Removes the local Nostr data folder (keys, event log, and cached media).
    public nonisolated static func erase(data: URL = dataFolder) throws {
        if FileManager.default.fileExists(atPath: data.path) {
            try FileManager.default.removeItem(at: data)
        }
    }

    /// Starts the local Nostr sidecar (if not already running) and returns
    /// its loopback server address and Bearer token.
    public func start(storageKey: String? = nil) async throws -> Server {
        if let server { return server }
        if let starting { return try await starting.value }
        let task = Task { try await launch(storageKey: storageKey) }
        starting = task
        defer { if starting == task { starting = nil } }
        return try await task.value
    }

    /// Stops `nostr-relay`. Waits for clean shutdown.
    public func stop(quietly: Bool = false) {
        starting?.cancel()
        try? relayStdin?.fileHandleForWriting.close()
        if let relayProcess {
            endProcess(relayProcess.processIdentifier, isRunning: { relayProcess.isRunning })
        }
        clear(quietly: quietly)
    }

    /// Stops the local Nostr sidecar and wipes its on-disk data folder (keys,
    /// event log, and cached media) when the Nostr protocol is removed (plan.md `d3 = b`).
    public func stopAndWipe(quietly: Bool = false) throws {
        stop(quietly: quietly)
        try Self.erase(data: data)
    }

    private func clear(quietly: Bool) {
        relayProcess = nil
        relayStdin = nil
        guard server != nil else { return }
        server = nil
        if !quietly { onChange?() }
    }

    private func launch(storageKey: String?) async throws -> Server {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)

        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var folder = data
        try? folder.setResourceValues(excluded)

        let relayPort = try BundledBridge.freePort()
        let token = try BundledStrut.newKey()

        let relay = Process()
        relay.executableURL = node
        relay.arguments = [relayScript.path]
        relay.currentDirectoryURL = relayScript.deletingLastPathComponent()
        relay.environment = Self.relayEnvironment(
            ProcessInfo.processInfo.environment,
            data: data,
            relayPort: relayPort,
            token: token,
            storageKey: storageKey
        )
        let input = Pipe(), output = Pipe()
        relay.standardInput = input
        relay.standardOutput = output
        relay.standardError = FileHandle.nullDevice

        let (listening, announce) = AsyncStream<Void>.makeStream()
        let reader = LineReader()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return announce.finish()
            }
            if reader.lines(adding: chunk).contains(where: { Self.isListeningLine($0, port: relayPort) }) {
                announce.yield()
                announce.finish()
            }
        }
        relay.terminationHandler = { [weak self] ended in
            Task { @MainActor in self?.ended(ended) }
        }

        try relay.run()
        self.relayProcess = relay
        self.relayStdin = input

        do {
            guard try await first(of: listening, within: Self.readyTimeout) != nil,
                  relay.isRunning, self.relayProcess === relay else {
                throw PeelError("Peel's Nostr sidecar \(relay.isRunning ? "did not listen in \(Int(Self.readyTimeout.components.seconds)) seconds" : "stopped as it started").")
            }
            let base = URL(string: "http://127.0.0.1:\(relayPort)")!
            try await Self.waitForHealth(base, while: { relay.isRunning })
            guard self.relayProcess === relay else { throw CancellationError() }
            let server = Server(base: base, token: token)
            self.server = server
            onChange?()
            return server
        } catch {
            if self.relayProcess === relay { stop(quietly: true) }
            throw error
        }
    }

    private func ended(_ ended: Process) {
        guard ended === relayProcess else { return }
        clear(quietly: false)
    }

    private static func waitForHealth(_ base: URL, while running: () -> Bool) async throws {
        let deadline = ContinuousClock.now + readyTimeout
        while ContinuousClock.now < deadline, running() {
            if let (status, _) = try? await Web.requestStrut(
                "GET", base.appending(path: "health"), limit: 4096, what: "the Nostr sidecar's health", timeout: 5
            ), status == 200 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PeelError("Peel's Nostr sidecar did not become healthy in \(Int(readyTimeout.components.seconds)) seconds.")
    }

    /// Clean environment for `nostr-relay`: loopback only, explicit `NOSTR_*`
    /// settings, `NOSTR_EXIT_ON_STDIN_EOF=1`, no leaked keys or `DYLD_*`.
    nonisolated static func relayEnvironment(
        _ inherited: [String: String],
        data: URL,
        relayPort: Int,
        token: String,
        storageKey: String? = nil
    ) -> [String: String] {
        var env = inherited.filter { $0.key == "TMPDIR" }
        env.merge([
            "NOSTR_DATA_DIR": data.path,
            "NOSTR_RELAY_HOST": "127.0.0.1",
            "NOSTR_RELAY_PORT": "\(relayPort)",
            "NOSTR_RELAY_TOKEN": token,
            "NOSTR_EXIT_ON_STDIN_EOF": "1",
        ]) { _, new in new }
        if let storageKey, !storageKey.isEmpty {
            env["NOSTR_STORAGE_KEY"] = storageKey
        }
        return env
    }

    /// True when `line` is relay.mjs's JSON listening announcement for `127.0.0.1:<port>`.
    nonisolated static func isListeningLine(_ line: String, port: Int) -> Bool {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["event"] as? String == "listening",
              json["host"] as? String == "127.0.0.1",
              let actual = json["port"] as? Int else { return false }
        return actual == port
    }
}
