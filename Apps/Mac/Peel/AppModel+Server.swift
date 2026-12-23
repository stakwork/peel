import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// Account › Connections › Private server: one server of the person's own, whose
/// app runs on Peel's strut and reaches it through a tunnel Peel keeps open
/// while its account is (docs/server-tunnel.md).
@MainActor @Observable
final class ServerState {
    enum Status { case connecting, connected, refused, silent }

    /// What the person gives their server, made when the form opens: this
    /// Mac's key for the tunnel and, after a colon, the one it approves with.
    var publicKey: String?
    var code: ServerCode?
    var status = Status.connecting
    var app: ServerApp?
    var problem: String?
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
        adding = false
    }
}

extension AppModel {
    var server: ServerState { macAgent.server }

    /// Whether a server can be added: this build has the tunnel, and the
    /// strut its app would run on is this Mac's.
    var takesServer: Bool { server.tunnel != nil && brain == .thisMac && hasOwnStrut }

    /// This Mac's keys for its server, kept from the first time they show.
    func prepareServer() {
        guard let profile else { return }
        do {
            let key = try KeptServer.read(in: profile.server).publicKey()
            // Without the second it can still look.
            server.publicKey = key
            server.publicKey = try "\(key):\(runApprovals.makeKey().hex)"
        } catch {
            server.problem = PeelError.noted(error, couldNot: String(localized: "make this Mac's key"))
        }
    }

    /// Opens the tunnel to the kept server, if there is one, and tells strut
    /// where it is: each time strut starts, and once a server is added.
    func connectServer() {
        guard let profile else { return }
        let found = Result { try KeptServer.existing(in: profile.server) }
        // None given: strut has none either.
        if case .success(let none) = found, none?.code == nil { return }
        server.opening?.cancel()
        guard takesServer, let tunnel = server.tunnel, let kept = try? found.get(), let code = kept.code.flatMap(ServerCode.init) else {
            // No tunnel now. strut may have the code from the last time, at a
            // port any program could have since.
            if let strut = memoryServer { server.opening = Task { try? await AutomationsClient(server: strut).removeServer() } }
            return
        }
        server.code = code
        server.status = .connecting
        server.problem = nil
        runApprovals.door = nil
        // Still starting: again once it runs (`lookForMemory`).
        guard let strut = memoryServer else { return }
        let client = AutomationsClient(server: strut)
        // It should not: a moment, then once more. Its port is free for any
        // program now, so nothing is asked there, and strut forgets it.
        tunnel.onEnd = { [weak self] in
            self?.server.opening?.cancel()
            self?.server.status = .silent
            self?.runApprovals.door = nil
            self?.server.opening = Task {
                try? await client.removeServer()
                self?.connectServer(in: .seconds(5))
            }
        }
        server.opening = Task {
            do {
                // The port of the last time, likewise.
                try await client.removeServer()
                let port = try await tunnel.start(kept, code)
                guard !Task.isCancelled else { return }
                try await client.setServer(code, port: port)
                runApprovals.door = code.door(port: port)
                server.app = try await client.serverApp()
                // Now and then, for as long as it is the server: a Mac that slept, a server that was away.
                var silent = 0
                while !Task.isCancelled {
                    let answer = await ServerTunnel.ask(code, port: port)
                    guard !Task.isCancelled else { return }
                    server.status = switch answer {
                    case .connected: .connected
                    case .refused: .refused
                    case .silent: .silent
                    }
                    // Away this long, two minutes or more: the tunnel itself may be stuck. A new one.
                    silent = answer == .silent ? silent + 1 : 0
                    if silent == 12 { return connectServer() }
                    try await Task.sleep(for: .seconds(answer == .connected ? 60 : 10))
                }
            } catch {
                guard !Task.isCancelled else { return }
                server.status = .silent
                server.problem = PeelError.noted(error, couldNot: String(localized: "connect to your server"))
                connectServer(in: .seconds(10))
            }
        }
    }

    /// Tries again after `wait`, unless something else does before.
    private func connectServer(in wait: Duration) {
        server.opening = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            connectServer()
        }
    }

    /// Keeps the code the server gave. Nil when done; else why not.
    func addServer(_ text: String) -> String? {
        guard let code = ServerCode(text) else { return String(localized: "That is not a whole code. Copy it again.") }
        guard let profile else { return String(localized: "Peel's account is not open.") }
        do {
            try runApprovals.set(code.approval, server: code.server)
            try KeptServer.read(in: profile.server).with(code: text).keep(in: profile.server)
        } catch let problem as RunProblem {
            return problem.description
        } catch {
            return PeelError.noted(error, couldNot: String(localized: "keep the code"))
        }
        server.adding = false
        connectServer()
        return nil
    }

    /// Closes the tunnel and forgets the server, this Mac's keys for it included.
    func removeServer() async {
        guard let profile else { return }
        // strut has the code too, and only a running one can forget it.
        guard let strut = memoryServer else {
            server.problem = String(localized: "Peel is still starting. Try again in a moment.")
            return
        }
        // Or it may give strut the code again.
        server.opening?.cancel()
        do {
            try await AutomationsClient(server: strut).removeServer()
            // What may be approved there first: the next one may be anyone's.
            try runApprovals.remove()
            try profile.server.delete()
            runApprovals.door = nil
            server.close()
        } catch {
            connectServer()
            server.problem = PeelError.noted(error, couldNot: String(localized: "remove your server"))
        }
    }

    /// Its app's page, once Apps has read it.
    var serverAppPage: WorkspaceApp? {
        server.app.flatMap { app in localApps.apps.first { $0.isOwn && $0.name.hasPrefix(app.package + "/") } }
    }
}
