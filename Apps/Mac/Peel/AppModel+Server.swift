import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// Account › Connections › Your server: one server of the person's own, whose
/// app runs on Peel's strut and reaches it through a tunnel Peel keeps open
/// while its account is (docs/server-tunnel.md).
@MainActor @Observable
final class ServerState {
    enum Status { case connecting, connected, refused, silent }

    /// What the person gives their server; made when the form opens.
    var publicKey: String?
    var code: ServerCode?
    var status = Status.connecting
    var app: ServerApp?
    var problem: String?
    var installing = false
    /// The form is open.
    var adding = false
    @ObservationIgnored let tunnel = ServerTunnel()
    /// The connecting under way, and which one it is: an older one's end changes nothing.
    @ObservationIgnored var opening: Task<Void, Never>?

    func close() {
        opening?.cancel()
        opening = nil
        tunnel?.stop()
        publicKey = nil
        code = nil
        status = .connecting
        app = nil
        problem = nil
        installing = false
        adding = false
    }
}

extension AppModel {
    var server: ServerState { macAgent.server }

    /// Whether a server can be added: this build has the tunnel, and the
    /// strut its app would run on is this Mac's.
    var takesServer: Bool { server.tunnel != nil && brain == .thisMac && hasOwnStrut }

    /// This Mac's key for its server, kept from the first time it shows.
    func prepareServer() {
        guard let profile, server.publicKey == nil else { return }
        do {
            server.publicKey = try KeptServer.read(in: profile.server).publicKey()
        } catch {
            server.problem = PeelError.noted(error, couldNot: String(localized: "make this Mac's key"))
        }
    }

    /// Opens the tunnel to the kept server, if there is one, and tells strut
    /// where it is: each time strut starts, and once a server is added.
    func connectServer() {
        guard takesServer, let profile, let tunnel = server.tunnel,
              let kept = KeptServer.existing(in: profile.server), let code = kept.code.flatMap(ServerCode.init) else { return }
        server.opening?.cancel()
        server.code = code
        server.status = .connecting
        server.problem = nil
        // Still starting: again once it runs (`lookForMemory`).
        guard let strut = memoryServer else { return }
        tunnel.onEnd = { [weak self] in
            // It should not: a moment, then once more.
            Task {
                try? await Task.sleep(for: .seconds(5))
                self?.connectServer()
            }
        }
        server.opening = Task {
            do {
                let port = try await tunnel.start(kept, code)
                guard !Task.isCancelled else { return }
                let client = AutomationsClient(server: strut)
                try await client.setServer(code, port: port)
                server.app = try await client.serverApp()
                // Now and then, for as long as it is the server: a Mac that slept, a server that was away.
                while !Task.isCancelled {
                    let answer = await ServerTunnel.ask(code, port: port)
                    guard !Task.isCancelled else { return }
                    server.status = switch answer {
                    case .connected: .connected
                    case .refused: .refused
                    case .silent: .silent
                    }
                    try await Task.sleep(for: .seconds(answer == .connected ? 60 : 10))
                }
            } catch {
                guard !Task.isCancelled else { return }
                server.status = .silent
                server.problem = PeelError.noted(error, couldNot: String(localized: "connect to your server"))
            }
        }
    }

    /// Keeps the code the server gave. Nil when done; else why not.
    func addServer(_ text: String) -> String? {
        guard ServerCode(text) != nil else { return String(localized: "That is not a whole code. Copy it again.") }
        guard let profile else { return String(localized: "Peel's account is not open.") }
        do {
            try KeptServer.read(in: profile.server).with(code: text).keep(in: profile.server)
        } catch {
            return PeelError.noted(error, couldNot: String(localized: "keep the code"))
        }
        server.adding = false
        connectServer()
        return nil
    }

    /// Closes the tunnel and forgets the server, this Mac's key for it included.
    func removeServer() async {
        guard let profile else { return }
        // Or it may give strut the code again.
        server.opening?.cancel()
        do {
            if let strut = memoryServer { try await AutomationsClient(server: strut).removeServer() }
            try profile.server.delete()
            server.close()
        } catch {
            connectServer()
            server.problem = PeelError.noted(error, couldNot: String(localized: "remove your server"))
        }
    }

    /// The app in `file` put on Peel's strut, then listed in Apps.
    func installServerApp(_ file: URL) async {
        guard let strut = memoryServer, !server.installing else { return }
        server.installing = true
        defer { server.installing = false }
        server.problem = nil
        do {
            // strut holds a package's zip to 64 MB: no more is read.
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 64 << 20 else { throw PeelError(String(localized: "That file is too big.")) }
            let client = AutomationsClient(server: strut)
            try await client.installServerApp(Data(contentsOf: file))
            server.app = try await client.serverApp()
            refreshApps(force: true)
        } catch {
            server.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
        }
    }

    /// Its app's page, once Apps has read it.
    var serverAppPage: WorkspaceApp? {
        server.app.flatMap { app in localApps.apps.first { $0.isOwn && $0.name.hasPrefix(app.package + "/") } }
    }
}
