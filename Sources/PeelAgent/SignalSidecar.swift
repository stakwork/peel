import Darwin
import Foundation
import PeelCore

/// Mac local Signal sidecar manager: runs `signal-cli` in JSON-RPC TCP daemon
/// mode alongside `signal-relay` on loopback (`127.0.0.1`) for Mac users who
/// haven't moved Peel Home to an always-on box yet (plan.md Item 1).
///
/// Signal keys, ratchet state, event log, and cached attachments live
/// exclusively under `data` (`~/Library/Application Support/Peel/Signal/`,
/// mode `0700`, excluded from backup) and move seamlessly with `strut move`
/// as the `signal` sidecar when moving to Peel Home.
@MainActor
public final class SignalSidecar: CustomReflectable {
    /// Never expose tokens in mirrors or logs.
    public nonisolated var customMirror: Mirror { Mirror(self, children: []) }

    /// Where Peel reaches the running local Signal relay, and the loopback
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

    /// The running local Signal relay; nil until ready and once stopped.
    public private(set) var server: Server?
    /// Called when `server` changes.
    public var onChange: (() -> Void)?

    private let signalCli: URL?
    private let externalCliPort: Int?
    private let node: URL
    private let relayScript: URL
    private let data: URL

    private var cliProcess: Process?
    private var relayProcess: Process?
    private var relayStdin: Pipe?
    private var starting: Task<Server, any Error>?

    static let readyTimeout: Duration = .seconds(15)

    /// Locates bundled `signal-cli`, Node, and `relay.mjs` inside `bundle`.
    public convenience init?(in bundle: Bundle = .main, data: URL) {
        let cli = bundle.bundleURL.appending(path: "Contents/Signal/signal-cli")
        let node = bundle.bundleURL.appending(path: "Contents/Strut/native/node")
        let relay = bundle.bundleURL.appending(path: "Contents/Signal/relay.mjs")
        self.init(signalCli: cli, node: node, relayScript: relay, data: data)
    }

    /// Runs both `signal-cli` and `signal-relay` from explicit paths.
    public init?(signalCli: URL, node: URL, relayScript: URL, data: URL) {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: signalCli.path),
              fm.isExecutableFile(atPath: node.path),
              fm.isReadableFile(atPath: relayScript.path) else { return nil }
        self.signalCli = signalCli
        self.externalCliPort = nil
        self.node = node
        self.relayScript = relayScript
        self.data = data
    }

    /// Runs `signal-relay` against an already-running `signal-cli` TCP daemon
    /// on loopback (used for integration tests with a mock daemon).
    public init?(node: URL, relayScript: URL, externalSignalCliPort: Int, data: URL) {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: node.path),
              fm.isReadableFile(atPath: relayScript.path),
              (1...65_535).contains(externalSignalCliPort) else { return nil }
        self.signalCli = nil
        self.externalCliPort = externalSignalCliPort
        self.node = node
        self.relayScript = relayScript
        self.data = data
    }

    /// Default Signal data folder on Mac: `~/Library/Application Support/Peel/Signal`.
    public nonisolated static let dataFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Peel/Signal")

    /// Data folder for `profile`: the app account's in Peel's folder, a
    /// development profile's inside its own directory.
    public nonisolated static func dataFolder(for profile: Profile) -> URL {
        switch profile.kind {
        case .app: dataFolder
        case .development: profile.directory.appending(path: "signal")
        }
    }

    /// Removes the local Signal data folder (keys, event log, and cached media).
    public nonisolated static func erase(data: URL = dataFolder) throws {
        if FileManager.default.fileExists(atPath: data.path) {
            try FileManager.default.removeItem(at: data)
        }
    }

    /// Starts the local Signal sidecar (if not already running) and returns
    /// its loopback server address and Bearer token.
    public func start(deviceName: String = "Peel Mac", storageKey: String? = nil) async throws -> Server {
        if let server { return server }
        if let starting { return try await starting.value }
        let task = Task { try await launch(deviceName: deviceName, storageKey: storageKey) }
        starting = task
        defer { if starting == task { starting = nil } }
        return try await task.value
    }

    /// Stops both `signal-relay` and `signal-cli`. Waits for clean shutdown.
    public func stop(quietly: Bool = false) {
        starting?.cancel()
        try? relayStdin?.fileHandleForWriting.close()
        if let relayProcess {
            endProcess(relayProcess.processIdentifier, isRunning: { relayProcess.isRunning })
        }
        if let cliProcess {
            endProcess(cliProcess.processIdentifier, isRunning: { cliProcess.isRunning })
        }
        clear(quietly: quietly)
    }

    /// Stops the local Signal sidecar and wipes its on-disk data folder (keys,
    /// event log, and cached media) when the Signal protocol is removed (plan.md `d3 = b`).
    public func stopAndWipe(quietly: Bool = false) throws {
        stop(quietly: quietly)
        try Self.erase(data: data)
    }

    private func clear(quietly: Bool) {
        relayProcess = nil
        relayStdin = nil
        cliProcess = nil
        guard server != nil else { return }
        server = nil
        if !quietly { onChange?() }
    }

    private func launch(deviceName: String, storageKey: String?) async throws -> Server {
        let cliDir = data.appending(path: "signal-cli")
        try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cliDir.path)

        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var folder = data
        try? folder.setResourceValues(excluded)

        let cliPort: Int
        if let externalCliPort {
            cliPort = externalCliPort
        } else {
            cliPort = try BundledBridge.freePort()
        }
        let relayPort = try BundledBridge.freePort()
        let token = try BundledStrut.newKey()

        // 1. Start signal-cli daemon when managed locally.
        if let signalCli {
            let cli = Process()
            cli.executableURL = signalCli
            cli.arguments = ["--config", cliDir.path, "daemon", "--tcp", "127.0.0.1:\(cliPort)"]
            cli.currentDirectoryURL = data
            cli.environment = Self.cliEnvironment(ProcessInfo.processInfo.environment)
            cli.standardInput = FileHandle.nullDevice
            cli.standardOutput = FileHandle.nullDevice
            cli.standardError = FileHandle.nullDevice
            try cli.run()
            self.cliProcess = cli
        }

        // 2. Start signal-relay on loopback.
        let relay = Process()
        relay.executableURL = node
        relay.arguments = [relayScript.path]
        relay.currentDirectoryURL = relayScript.deletingLastPathComponent()
        relay.environment = Self.relayEnvironment(
            ProcessInfo.processInfo.environment,
            data: data,
            cliPort: cliPort,
            relayPort: relayPort,
            token: token,
            deviceName: deviceName,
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
                throw PeelError("Peel's Signal sidecar \(relay.isRunning ? "did not listen in \(Int(Self.readyTimeout.components.seconds)) seconds" : "stopped as it started").")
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
                "GET", base.appending(path: "health"), limit: 4096, what: "the Signal sidecar's health", timeout: 5
            ), status == 200 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PeelError("Peel's Signal sidecar did not become healthy in \(Int(readyTimeout.components.seconds)) seconds.")
    }

    /// Clean environment for `signal-cli`: only minimal system paths/temp dir,
    /// never Peel's secrets or `DYLD_*`.
    nonisolated static func cliEnvironment(_ inherited: [String: String]) -> [String: String] {
        inherited.filter { ["PATH", "HOME", "TMPDIR", "JAVA_HOME"].contains($0.key) }
    }

    /// Clean environment for `signal-relay`: loopback only, explicit `SIGNAL_*`
    /// settings, `SIGNAL_EXIT_ON_STDIN_EOF=1`, no leaked keys or `DYLD_*`.
    nonisolated static func relayEnvironment(
        _ inherited: [String: String],
        data: URL,
        cliPort: Int,
        relayPort: Int,
        token: String,
        deviceName: String,
        storageKey: String? = nil
    ) -> [String: String] {
        var env = inherited.filter { $0.key == "TMPDIR" }
        env.merge([
            "SIGNAL_DATA_DIR": data.path,
            "SIGNAL_CLI_HOST": "127.0.0.1",
            "SIGNAL_CLI_PORT": "\(cliPort)",
            "SIGNAL_CLI_ATTACHMENTS_DIR": data.appending(path: "signal-cli/attachments").path,
            "SIGNAL_RELAY_HOST": "127.0.0.1",
            "SIGNAL_RELAY_PORT": "\(relayPort)",
            "SIGNAL_RELAY_TOKEN": token,
            "SIGNAL_DEVICE_NAME": deviceName,
            "SIGNAL_EXIT_ON_STDIN_EOF": "1",
        ]) { _, new in new }
        if let storageKey, !storageKey.isEmpty {
            env["SIGNAL_STORAGE_KEY"] = storageKey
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
