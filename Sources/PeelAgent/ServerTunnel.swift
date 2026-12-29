import AgentKit
import Foundation
import PeelCore

/// The tunnel to one of the person's own servers: `peel-tunnel` (Tunnel/, in
/// `Contents/Tunnel`), a WireGuard end that lives in a process and no more:
/// no VPN, no network interface, no route. It listens on 127.0.0.1 and what
/// connects there reaches the one address behind the tunnel, which asks for
/// the code's token. The key goes over its stdin, never in an argument, the
/// environment or a file, and it exits when that pipe closes, so with Peel.
@MainActor
public final class ServerTunnel {
    /// Called when it stopped on its own.
    public var onEnd: (() -> Void)?
    private let executable: URL
    private var process: Process?
    private var stdin: Pipe?
    /// Where it listens on this Mac, while it runs.
    public private(set) var port: Int?

    /// This build has one.
    public static let isBundled = ServerTunnel() != nil

    /// It looks its server's name up first, and everything is slow in a Peel
    /// whose windows are all hidden.
    static let readyTimeout: Duration = .seconds(60)

    public convenience init?(in bundle: Bundle = .main) {
        self.init(executable: bundle.bundleURL.appending(path: "Contents/Tunnel/peel-tunnel"))
    }

    public init?(executable: URL) {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        self.executable = executable
    }

    private struct Settings: Encodable {
        let private_key, address, peer, endpoint, door: String
    }

    /// Starts it, in place of one running: its port on this Mac. The server
    /// may be away; the port is there all the same.
    public func start(_ kept: KeptServer, _ code: ServerCode) async throws -> Int {
        stop()
        let settings = Settings(private_key: kept.privateKey.base64EncodedString(), address: code.address,
                                peer: code.peer, endpoint: code.endpoint, door: code.door)
        let process = Process()
        process.executableURL = executable
        process.environment = [:]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let (ready, announce) = AsyncStream<Int>.makeStream()
        let reader = LineReader()
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return announce.finish()
            }
            for line in reader.lines(adding: chunk) {
                if let port = Self.readyPort(line) { announce.yield(port) }
            }
        }
        process.terminationHandler = { [weak self] ended in
            Task { @MainActor in self?.ended(ended) }
        }
        try process.run()
        self.process = process
        stdin = input
        // One that exits at once closes its end: an error here, not a SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(settings) + Data("\n".utf8))
        guard let port = try await first(of: ready, within: Self.readyTimeout), self.process === process else {
            if self.process === process { stop() }
            throw PeelError(String(localized: "The connection to your server did not start.", table: "Shared"))
        }
        // Given up meanwhile: nobody may be told this port any more (`retire`).
        guard !Task.isCancelled else {
            stop()
            throw CancellationError()
        }
        self.port = port
        return port
    }

    /// Its port is given to nobody any more. It still runs, so that no other
    /// program has that port, until `stop`, or `start` in its place.
    public func retire() { port = nil }

    public func stop() {
        guard let process else { return }
        self.process = nil
        port = nil
        try? stdin?.fileHandleForWriting.close()
        stdin = nil
        endProcess(process.processIdentifier, isRunning: { process.isRunning })
    }

    private func ended(_ ended: Process) {
        guard ended === process else { return }
        process = nil
        port = nil
        stdin = nil
        onEnd?()
    }

    nonisolated static func readyPort(_ line: String) -> Int? {
        guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              json["event"] as? String == "ready", let port = json["port"] as? Int, (1...65_535).contains(port) else { return nil }
        return port
    }

    /// How a server answers through the tunnel.
    public enum Answer: Equatable, Sendable { case connected, refused, silent }

    /// Asks the server for its own description, with the code's token.
    public nonisolated static func ask(_ code: ServerCode, port: Int, within timeout: TimeInterval = 12) async -> Answer {
        guard let url = URL(string: "http://127.0.0.1:\(port)/o/servers/\(code.server)/info.json"),
              let (status, _) = try? await Web.requestStrut("GET", url, bearer: code.token, limit: 64 * 1024,
                                                            what: "the server", timeout: timeout) else { return .silent }
        switch status {
        // 404: there, and its runner has yet to say what it is.
        case 200, 404: return .connected
        case 401, 403: return .refused
        default: return .silent
        }
    }

    /// The app's file the server has for whoever it lets in. Not checked yet:
    /// the code says which app it must be (`ServerCode.app`).
    public nonisolated static func app(_ code: ServerCode, port: Int) async throws -> Data {
        guard let url = URL(string: "http://127.0.0.1:\(port)/o/servers/\(code.server)/app.zip") else { throw PeelError("could not address the server") }
        let (status, file) = try await Web.requestStrut("GET", url, bearer: code.token, limit: AutomationsClient.appFileLimit, what: "the app")
        switch status {
        case 200: return file
        case 404: throw PeelError(String(localized: "Your server doesn't have it. Ask for the file, and add it in All apps.", table: "Shared"))
        default: throw PeelError("the server answered \(status)")
        }
    }
}

/// An app for a server, on Peel's strut: a package that asks for its code.
public struct ServerApp: Equatable, Sendable {
    /// `stakwork/lightning`.
    public let package: String
    public let version: String?
    /// As `AppPackage.digest`.
    public let digest: String?
}

extension AutomationsClient {
    /// Gives `package`, and no other app, the server's code at the tunnel's
    /// port on this Mac.
    public func setServer(_ code: ServerCode, port: Int, for package: String) async throws {
        _ = try await call("PUT", Self.serverSecret(package), ["value": .string(try code.forStrut(port: port))], what: "the server")
    }

    /// Takes the server they were given from each of `packages`.
    public func removeServer(from packages: [String]) async throws {
        for package in packages {
            let (status, data) = try await request("DELETE", Self.serverSecret(package), nil, what: "the server")
            if status != 404 { _ = try Self.read(status, data) }
        }
    }

    /// strut knows no server any more: what it kept of the last time, at ports
    /// any program could have by now, for `packages` and every app installed,
    /// and the one for all of them that an earlier Peel gave.
    public func forgetServers(_ packages: [String]) async throws {
        try await deleteSecrets([ServerCode.secret, ServerStep.portSecret, ServerStep.tokenSecret], what: "the server")
        try await removeServer(from: Set(packages + serverApps().map(\.package)).sorted())
    }

    private static func serverSecret(_ package: String) -> String { "packages/\(package)/secrets/\(ServerCode.secret)" }

    /// The apps installed that ask for a server.
    public func serverApps() async throws -> [ServerApp] {
        let packages = try await call("GET", "packages", what: "the apps")["packages"]?.array ?? []
        return packages.filter { $0["secrets"]?.array?.contains(.string(ServerCode.secret)) == true }.compactMap { one in
            one["package"]?.string.map { ServerApp(package: $0, version: one["version"]?.string, digest: one["digest"]?.string) }
        }
    }
}
