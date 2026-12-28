import AgentKit
import Foundation
import os
import PeelCore
import PeelDiagnostics

/// The strut Peel ships in `Contents/Strut` (scripts/stage-strut.sh): its
/// desktop package and the Node that runs it, started once per launch and
/// stopped when Peel quits. Its key is made here for this launch and kept
/// only in memory; its address is the port the OS gives it, read from its
/// ready line. It exits by itself when Peel goes away, however that
/// happens: its stdin is a pipe only Peel holds (`STRUT_EXIT_ON_STDIN_EOF`).
/// Its secret store (the connected model's key, the bridge's port and
/// token) is encrypted with a key the account keeps (`Profile.strutKey`),
/// made on its first start.
/// Its workspace and the memory graph are in the folder it is given (the app
/// account's under Application Support), and go with the account (`erase`).
/// Its workspace (workflows, steps, automations) is one Ladybug file,
/// `workspace/graph/graph.lbug`, which strut fills from the old files once.
@MainActor
public final class BundledStrut {
    /// The running strut's address and key; nil until it is ready and
    /// once it has stopped.
    public private(set) var server: MemoryServer?
    /// Called when `server` changes, ready or stopped.
    public var onChange: (() -> Void)?
    /// Which agents reach each MCP server (Connections), kept beside its
    /// data and read into the host delta from its next start.
    public var grants: MCPGrants { MCPGrants.read(in: data) }
    /// The grants its running process was started with: a change since
    /// (kept while it was starting) needs one more start.
    public private(set) var launchedGrants: MCPGrants?
    /// Started with grants that have changed since.
    public var launchedStale: Bool { launchedGrants.map { $0 != grants } ?? false }

    public func keep(_ grants: MCPGrants) throws {
        try grants.write(in: data)
    }
    /// Whether an MCP server on this Mac may be registered
    /// (`STRUT_MCP_LOCAL`): a development profile's test server only.
    public var allowsLocalMCP = false
    /// The Mac's strut while Peel Home is on the box (`HomeClient`): its
    /// scheduler off (`STRUT_SCHEDULER=0`) and its `home-sync` workflow seeded
    /// (`STRUT_HOME_SYNC=copy`). The box's CA is in its peer record.
    public var isHomeClient = false

    let folder: URL
    private let data: URL
    private let secretKey: any SecretItem
    private var process: Process?
    private var stdin: Pipe?
    /// The last of its stderr, kept for the diagnostics record when it exits on its own.
    private var errorTail: StderrTail?
    private var starting: Task<MemoryServer, any Error>?

    /// How long strut may take to say it is ready. Long: macOS runs all of a
    /// hidden Peel at its lowest priority, where the 15 s of a busy Mac are
    /// over 70. One that exits is seen at once.
    static let readyTimeout: Duration = .seconds(120)

    /// The strut in `bundle`, if it has one, its secrets encrypted with the key kept in `secretKey`.
    public convenience init?(in bundle: Bundle = .main, data: URL = BundledStrut.dataFolder, secretKey: any SecretItem) {
        self.init(folder: bundle.bundleURL.appending(path: "Contents/Strut"), data: data, secretKey: secretKey)
    }

    /// The strut package in `folder` (its `desktop.js` and `native/node`),
    /// if there is one: for the tests and journeys, which are not inside
    /// Peel.app, the one `stage-strut.sh` staged (`staged`).
    public init?(folder: URL, data: URL, secretKey: any SecretItem) {
        guard FileManager.default.isExecutableFile(atPath: folder.appending(path: "native/node").path),
              FileManager.default.fileExists(atPath: folder.appending(path: "desktop.js").path) else { return nil }
        self.folder = folder
        self.data = data
        self.secretKey = secretKey
    }

    /// Where its workspace and the memory graph live: beside the profiles, in Peel's folder.
    public nonisolated static let dataFolder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "Peel/Strut")

    /// The data folder `profile`'s agent uses: the app account's in Peel's
    /// folder, a development profile's inside its own, so a test account
    /// never writes to the real memory.
    public nonisolated static func dataFolder(for profile: Profile) -> URL {
        switch profile.kind {
        case .app: dataFolder
        case .development: profile.directory.appending(path: "strut")
        }
    }

    /// The strut `scripts/stage-strut.sh` staged once for this Mac, which
    /// every checkout's `bundle-app.sh` copies into `Contents/Strut`.
    public nonisolated static let staged = ProcessInfo.processInfo.environment["PEEL_STRUT_STAGE"].map { URL(filePath: $0) }
        .map { $0.appending(path: "strut") }
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/dev.peel.build/strut/strut")

    /// Stops it and removes its workspace and memory graph: what the agent
    /// remembered and the automations it ran, so a later account starts empty.
    public func erase() throws {
        stop(quietly: true)
        try Self.erase(data: data)
    }

    /// Removes a workspace and memory graph, whether or not this build ships
    /// a strut to run them.
    public nonisolated static func erase(data: URL = dataFolder) throws {
        if FileManager.default.fileExists(atPath: data.path) { try FileManager.default.removeItem(at: data) }
    }

    /// Starts it, unless it is running or starting: its server once ready.
    public func start() async throws -> MemoryServer {
        if let server { return server }
        if let starting { return try await starting.value }
        let task = Task { try await launch() }
        starting = task
        defer { if starting == task { starting = nil } }
        return try await task.value
    }

    /// Detaches the running process for shutdown without waiting: cancels any
    /// in-flight start, closes stdin, and clears local state so several
    /// services can be ended in parallel (`endProcesses`).
    public func detachForStop(quietly: Bool = false) -> Process? {
        starting?.cancel()
        starting = nil
        guard let process else { return nil }
        self.process = nil
        try? stdin?.fileHandleForWriting.close()
        stdin = nil
        if server != nil {
            server = nil
            if !quietly { onChange?() }
        }
        return process
    }

    /// Stops it: its stdin closed and SIGTERM, then SIGKILL if it is still
    /// there after two seconds. Waits, so Peel's quit outlives it. `quietly`
    /// (quitting, erasing): no `onChange`.
    public func stop(quietly: Bool = false) {
        guard let process = detachForStop(quietly: quietly) else { return }
        // Gone before it returns, so nothing writes its graph once its folder is moved (`PeelHomeMove`).
        endProcess(process.processIdentifier, isRunning: { process.isRunning })
    }

    private func launch() async throws -> MemoryServer {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: data.path)
        removeOldMemory()
        let key = try Self.newKey()
        let secrets = try Self.secretKey(in: secretKey)
        // Peel's part of the orchestrator strut seeds at boot (`Orchestrator`), written each launch.
        let hostConfig = data.appending(path: "host-config.json")
        let grants = grants
        try Orchestrator.hostConfig(grants: grants).write(to: hostConfig, options: .atomic)
        launchedGrants = grants
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostConfig.path)
        // Read each start, so a coding agent installed since is found.
        let path = await Self.loginShellPath()
        let process = Process()
        process.executableURL = folder.appending(path: "native/node")
        process.arguments = [folder.appending(path: "desktop.js").path]
        process.currentDirectoryURL = folder
        process.environment = Self.environment(ProcessInfo.processInfo.environment, key: key, secretKey: secrets, data: data,
                                               hostConfig: hostConfig, path: path, allowsLocalMCP: allowsLocalMCP,
                                               homeClient: isHomeClient)
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        // Its log may hold what the agent was asked: only the last 2 KiB are
        // kept, in memory, and written redacted (to the diagnostics folder)
        // if it exits on its own. Always read, so it never blocks on a full pipe.
        let tail = StderrTail()
        process.standardError = errors
        errors.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil } else { tail.append(chunk) }
        }

        // Read to the end, so strut never stalls on a full pipe; the first ready line is the one.
        let (ready, announce) = AsyncStream<MemoryServer>.makeStream()
        let reader = LineReader()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return announce.finish()
            }
            for line in reader.lines(adding: chunk) {
                if let server = Self.readyServer(line, key: key) { announce.yield(server) }
            }
        }
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in self?.ended(ended) }
        }
        try process.run()
        self.process = process
        errorTail = tail
        stdin = input

        let server = try await first(of: ready, within: Self.readyTimeout)
        guard let server, self.process === process else {
            // Its output can end a moment before it is reaped.
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if !process.isRunning { Self.recordExit(process, tail: tail) }
            let why = process.isRunning ? "did not answer in \(Int(Self.readyTimeout.components.seconds)) seconds"
                : "exited with status \(process.terminationStatus)"
            if self.process === process { stop(quietly: true) }
            throw PeelError("Peel's strut \(why).")
        }
        // Before anyone reads memory: what the old database held, on the graph.
        await importMemoryOnce(on: server)
        guard self.process === process else { throw PeelError(String(localized: "Peel's strut stopped as it started.", table: "Shared")) }
        self.server = server
        onChange?()
        return server
    }

    /// Where the one-off import of the old memory database is recorded:
    /// once it is there at `memoryImportVersion`, the import never runs again
    /// for this data folder.
    var memoryImportRecord: URL { data.appending(path: "graph-memory-import.json") }

    /// The import's version: a record older than it runs the import again,
    /// which repairs what the earlier one wrote (strut#482). 1 is a record
    /// with no version.
    nonisolated static let memoryImportVersion = 2

    /// strut's `graph/import-memory`, the first time strut starts here with
    /// memory on the graph: the old database's entities and facts copied into `private`
    /// (strut reads it and never changes it; what has no place on the graph
    /// is dropped; again, it repairs what an earlier import wrote). Its counts
    /// are logged and kept in `memoryImportRecord`. A failure is logged and
    /// tried again at the next start; strut runs on either way.
    func importMemoryOnce(on server: MemoryServer) async {
        if memoryImported { return }
        do {
            // Slow: on a first start it shares the graph with the embedding of every node.
            let output = try await server.run(step: "graph/import-memory", [:], slow: true)
            // A step's failure comes back as its words, not counts: not done.
            guard output.object != nil else { throw PeelError(TextLine.clean(output.string ?? "no counts", max: 300)) }
            let counts = ["imported", "already", "skipped"].map { ($0, output[$0]?.int ?? 0) }
            var record: [String: AgentKit.JSONValue] = ["at": .string(Date.now.formatted(.iso8601)), "version": .number(Double(Self.memoryImportVersion))]
            for (key, count) in counts { record[key] = .number(Double(count)) }
            try Data(AgentKit.JSONValue.object(record).jsonString.utf8).write(to: memoryImportRecord, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: memoryImportRecord.path)
            let line = counts.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
            Self.log.info("graph memory import: \(line, privacy: .public)")
        } catch {
            Self.log.error("graph memory import failed; tried again at the next start: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// The import record is there at `memoryImportVersion`: written only
    /// once an import succeeded.
    var memoryImported: Bool {
        guard let held = try? Data(contentsOf: memoryImportRecord) else { return false }
        return (try? AgentKit.JSONValue(parsing: String(decoding: held, as: UTF8.self)))?["version"]?.int ?? 1 >= Self.memoryImportVersion
    }

    /// The old memory database, where strut's `memory/_db.ts` finds it
    /// (`<STRUT_WORKSPACE>/memory/graph.lbug`; Peel sets no `STRUT_MEMORY_DB`).
    var oldMemory: URL { data.appending(path: "workspace/memory/graph.lbug") }

    /// The one copy of `oldMemory` kept once it is removed.
    var oldMemoryBackup: URL { oldMemory.appendingPathExtension("pre-graph.bak") }

    /// Removes the old memory database once the import of it succeeded at
    /// this version, a copy kept beside it first (`oldMemoryBackup`), so
    /// nothing is lost if the import missed something. Before strut starts,
    /// so nothing has it open. Never when the import failed or never ran;
    /// a failure is logged and tried again at the next start. Ladybug's log
    /// of what a database not closed cleanly has yet to write (`<file>.wal`)
    /// goes with it, so the copy opens as the database was.
    func removeOldMemory() {
        let files = FileManager.default
        guard memoryImported, files.fileExists(atPath: oldMemory.path) else { return }
        let pairs = [(oldMemory, oldMemoryBackup), (oldMemory.appendingPathExtension("wal"), oldMemoryBackup.appendingPathExtension("wal"))]
            .filter { files.fileExists(atPath: $0.0.path) }
        do {
            if !files.fileExists(atPath: oldMemoryBackup.path) {
                for (file, copy) in pairs { try files.copyItem(at: file, to: copy) }
            }
            // The database last, so a failure part way leaves it to be tried again.
            for (file, _) in pairs.reversed() { try files.removeItem(at: file) }
            Self.log.info("old memory database removed; its copy is kept")
        } catch {
            Self.log.error("old memory database not removed: \(error.localizedDescription, privacy: .private)")
        }
    }

    private static let log = Logger(subsystem: "dev.peel.mac", category: "strut")

    /// An exit strut was not asked to make: its reason and status, and its
    /// last words redacted, in the diagnostics record (no argument or
    /// environment). Nothing leaves this Mac.
    private static func recordExit(_ process: Process, tail: StderrTail) {
        Diagnostics.recordStrutExit(
            reason: process.terminationReason == .exit ? .exit : .uncaughtSignal,
            status: process.terminationStatus, stderrTail: tail.text)
    }

    private func ended(_ ended: Process) {
        guard ended === process else { return }
        if let errorTail { Self.recordExit(ended, tail: errorTail) }
        process = nil
        stdin = nil
        guard server != nil else { return }
        server = nil
        onChange?()
    }

    /// The server a ready line names, `{"event":"ready","port":…,"host":"127.0.0.1","key":…}`,
    /// only on this Mac and only with the key Peel gave it.
    nonisolated static func readyServer(_ line: String, key: String) -> MemoryServer? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              json["event"] as? String == "ready", json["host"] as? String == "127.0.0.1",
              let port = json["port"] as? Int, (1...65_535).contains(port),
              json["key"] as? String == key,
              let url = URL(string: "http://127.0.0.1:\(port)") else { return nil }
        return MemoryServer(base: url, key: key)
    }

    /// 32 random bytes as hex: a key or a token for this launch.
    public nonisolated static func newKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PeelError("could not make a key")
        }
        return bytes.hex
    }

    /// The key kept in `item`, or a new random one kept there.
    nonisolated static func secretKey(in item: any SecretItem) throws -> String {
        if let kept = try item.read(), let key = String(data: kept, encoding: .utf8), key.count == 64 { return key }
        let key = try Self.newKey()
        try item.write(Data(key.utf8))
        return key
    }

    /// What starts the line `loginShellPath` reads the PATH from.
    nonisolated static let pathMark = "__PEEL_PATH__"

    /// The person's PATH as their login shell sets it up, which strut runs
    /// on so it finds the coding agents installed here (`npx`, `claude`,
    /// `codex`: strut's `acp/agents`, which Jamie offers). Peel opened from
    /// the Dock or Finder gets launchd's (`/usr/bin:/bin:/usr/sbin:/sbin`),
    /// with no Homebrew or nvm. An interactive login shell reads the files
    /// people put PATH in (.zprofile, .zshrc, .bash_profile); `printenv`
    /// prints it with colons in any shell, fish's too. Whatever else the
    /// shell prints is ignored, and the marked line is taken as soon as it
    /// comes, so something the shell starts that keeps its output open
    /// holds nothing up. Nil when the shell cannot start, says nothing or
    /// does not answer within `timeout`: strut then runs on Peel's own PATH.
    /// In the sandbox (a Release build) the shell reads none of the person's files.
    nonisolated static func loginShellPath(
        shell: String? = ProcessInfo.processInfo.environment["SHELL"], within timeout: Duration = .seconds(5)
    ) async -> String? {
        let process = Process()
        process.executableURL = URL(filePath: shell.flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh")
        process.arguments = ["-ilc", "printf '\\n\(pathMark)'; /usr/bin/printenv PATH"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let (marked, announce) = AsyncStream<String>.makeStream()
        let reader = LineReader()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return announce.finish()
            }
            for line in reader.lines(adding: chunk) where line.hasPrefix(pathMark) {
                announce.yield(String(line.dropFirst(pathMark.count)))
            }
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        let path = (try? await first(of: marked, within: timeout)) ?? nil
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        let found = path?.trimmingCharacters(in: .whitespaces) ?? ""
        return found.isEmpty ? nil : found
    }

    /// Peel's own environment without anything that would change how Node,
    /// strut or its OpenSSL runs (`DYLD_*`, `NODE_*`, `STRUT_*`, `OPENSSL_*`,
    /// `SSL_CERT_*`) or that is Peel's own (`PEEL_*`, the CLI's model key
    /// among them), without a model provider's key (strut takes the connected
    /// model's from its secret store, `AutomationsClient.setModel`, so one
    /// disconnected is gone), and then strut's: this Mac only, a port the OS picks,
    /// Peel's keys and folders, exit with Peel. Its OpenSSL (Ladybug's) reads no
    /// configuration and loads no engine or provider: it was built for
    /// Homebrew's folders, which another user may own. `hostConfig`: the
    /// file of Peel's delta for the workflows strut ships (`STRUT_HOST_CONFIG`).
    /// `homeClient`: the Mac's strut while Peel Home is on the box, which
    /// runs no automations and syncs with the box (`STRUT_HOME_SYNC=copy`).
    /// `path`: the login shell's PATH (`loginShellPath`) in place of Peel's.
    /// An app that shares its data, run here from a linked Stadeum server,
    /// keeps it on that server (`STRUT_SHARED_DATA=home`, docs/box-apps.md).
    nonisolated static func environment(
        _ inherited: [String: String], key: String, secretKey: String, data: URL, hostConfig: URL, path: String? = nil,
        allowsLocalMCP: Bool = false, homeClient: Bool = false
    ) -> [String: String] {
        var environment = inherited.filter { name, _ in
            // A company's extra certificates, which Node otherwise lacks behind a proxy that inspects TLS.
            name == "NODE_EXTRA_CA_CERTS"
                || !["DYLD_", "NODE_", "STRUT_", "OPENSSL_", "SSL_CERT_", "PEEL_"].contains { name.hasPrefix($0) }
                && !AutomationsClient.keySecrets.contains(name)
        }
        if let path { environment["PATH"] = path }
        environment.merge([
            "STRUT_HOST": "127.0.0.1",
            "STRUT_PORT": "0",
            "STRUT_API_KEY": key,
            "STRUT_READY_KEY": "1",
            "STRUT_SECRET_KEY": secretKey,
            "STRUT_WORKSPACE_BACKEND": "ladybug",
            "STRUT_WORKSPACE": data.appending(path: "workspace").path,
            "STRUT_CACHE_DIR": data.appending(path: "cache").path,
            "STRUT_HOST_CONFIG": hostConfig.path,
            "STRUT_EXIT_ON_STDIN_EOF": "1",
            "STRUT_MCP_LOCAL": allowsLocalMCP ? "1" : "0",
            "STRUT_SHARED_DATA": "home",
            "OPENSSL_CONF": "/dev/null",
            "OPENSSL_MODULES": "/var/empty",
            "OPENSSL_ENGINES": "/var/empty",
        ]) { _, new in new }
        if homeClient {
            environment["STRUT_SCHEDULER"] = "0"
            environment["STRUT_HOME_SYNC"] = "copy"
        }
        // strut clears its environment at boot (strut's env.ts); a stand-in model on this Mac (the
        // tests') is kept for the model library, which reads it from there. Any other is ignored.
        let loopback: Set = ["127.0.0.1", "localhost", "::1"]
        if let host = environment["ANTHROPIC_BASE_URL"].flatMap(URL.init(string:))?.host(percentEncoded: false), loopback.contains(host) {
            environment["STRUT_ENV_KEEP"] = "ANTHROPIC_BASE_URL"
        }
        return environment
    }
}

/// The first thing `stream` yields within `timeout`; nil if it ends or the time runs out first.
func first<T: Sendable>(of stream: AsyncStream<T>, within timeout: Duration) async throws -> T? {
    try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { await stream.first { _ in true } }
        group.addTask {
            try await Task.sleep(for: timeout)
            return nil
        }
        let first = try await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// Ends process `pid`: SIGTERM, then SIGKILL if it is still there after two
/// seconds; returns once it is gone, or a second after the SIGKILL.
func endProcess(_ pid: pid_t, isRunning: () -> Bool) {
    endProcesses([(pid: pid, isRunning: isRunning)], sigtermTimeout: 2, sigkillTimeout: 1)
}

/// Ends every running process in `targets` in parallel: SIGTERM to all, then
/// SIGKILL to any still running after `sigtermTimeout`, returning once all
/// are gone or `sigkillTimeout` after the SIGKILL.
public func endProcesses(
    _ targets: [(pid: pid_t, isRunning: () -> Bool)],
    sigtermTimeout: TimeInterval = 1.5,
    sigkillTimeout: TimeInterval = 0.5
) {
    let active = targets.filter { $0.isRunning() }
    guard !active.isEmpty else { return }
    for target in active { kill(target.pid, SIGTERM) }
    let deadline = Date.now.addingTimeInterval(sigtermTimeout)
    while active.contains(where: { $0.isRunning() }), Date.now < deadline { usleep(50_000) }
    let survivors = active.filter { $0.isRunning() }
    guard !survivors.isEmpty else { return }
    for target in survivors { kill(target.pid, SIGKILL) }
    let killed = Date.now.addingTimeInterval(sigkillTimeout)
    while survivors.contains(where: { $0.isRunning() }), Date.now < killed { usleep(10_000) }
}

/// Ends every running `Process` in parallel under one shared timeout.
public func endProcesses(
    _ processes: [Process],
    sigtermTimeout: TimeInterval = 1.5,
    sigkillTimeout: TimeInterval = 0.5
) {
    endProcesses(
        processes.map { process in (pid: process.processIdentifier, isRunning: { process.isRunning }) },
        sigtermTimeout: sigtermTimeout,
        sigkillTimeout: sigkillTimeout
    )
}

/// Lines from chunks of a pipe's output, read on Foundation's own queue
/// (`readabilityHandler`), not the concurrency pool, which busy work can
/// starve while strut (or the bridge) waits on a full pipe.
final class LineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()

    func lines(adding chunk: Data) -> [String] {
        lock.withLock {
            pending.append(chunk)
            var lines: [String] = []
            while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                pending.removeSubrange(...end)
            }
            return lines
        }
    }
}
