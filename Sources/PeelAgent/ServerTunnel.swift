import AgentKit
import Foundation
import PeelCore

/// The tunnel to the person's own server: `peel-tunnel` (Tunnel/, in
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

    static let readyTimeout: Duration = .seconds(10)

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
        return port
    }

    public func stop() {
        guard let process else { return }
        self.process = nil
        try? stdin?.fileHandleForWriting.close()
        stdin = nil
        endProcess(process.processIdentifier, isRunning: { process.isRunning })
    }

    private func ended(_ ended: Process) {
        guard ended === process else { return }
        process = nil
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
}

/// An app for a server, on Peel's strut: a package that asks for its code.
public struct ServerApp: Equatable, Sendable {
    /// `stakwork/lightning`.
    public let package: String
    public let version: String?
}

extension AutomationsClient {
    /// Gives strut the server's code at the tunnel's port on this Mac.
    public func setServer(_ code: ServerCode, port: Int) async throws {
        _ = try await call("PUT", "secrets/\(ServerCode.secret)", ["value": .string(try code.forStrut(port: port))], what: "the server")
    }

    public func removeServer() async throws {
        try await deleteSecrets([ServerCode.secret], what: "the server")
    }

    /// The app installed for the server, if there is one.
    public func serverApp() async throws -> ServerApp? {
        let packages = try await call("GET", "packages", what: "the apps")["packages"]?.array ?? []
        let one = packages.first { $0["secrets"]?.array?.contains(.string(ServerCode.secret)) == true }
        return one?["package"]?.string.map { ServerApp(package: $0, version: one?["version"]?.string) }
    }

    /// Installs the app in `file`, a package's `.zip` (strut's `POST
    /// /packages/import`), once strut has read what it is: one that asks for
    /// no server is refused, and nothing is installed.
    public func installServerApp(_ file: Data) async throws {
        let info = try await upload(file, "packages/import")
        guard info["requires"]?["secrets"]?.array?.contains(.string(ServerCode.secret)) == true else {
            throw PeelError(String(localized: "That app is not for a server.", table: "Shared"))
        }
        guard let id = try await upload(file, "packages/import?install=true")["install"]?["id"]?.string else {
            throw PeelError("strut's reply was unreadable.")
        }
        // Its app is built as it goes in: seconds, more on a slow Mac.
        for _ in 0..<240 {
            let install = try await call("GET", "packages/installs/\(id)", what: "the app")
            switch install["status"]?.string {
            case "done": return
            case "failed": throw PeelError(TextLine.clean(install["error"]?.string ?? "it failed", max: 300))
            default: try await Task.sleep(for: .milliseconds(500))
            }
        }
        throw PeelError(String(localized: "The app is still installing. Look in Apps in a minute.", table: "Shared"))
    }

    private func upload(_ file: Data, _ path: String) async throws -> AgentKit.JSONValue {
        guard let url = URL(string: path, relativeTo: server.base)?.absoluteURL else { throw PeelError("could not address strut") }
        let (status, data) = try await Web.requestStrut("POST", url, json: file, bearer: server.key,
                                                        headers: ["Content-Type": "application/zip"],
                                                        limit: MemoryServer.replyLimit, what: "the app", slow: true)
        return try Self.read(status, data)
    }
}
