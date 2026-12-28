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
    /// The code just pasted names an app: offered once, where the server shows, when it answers.
    var offersApp = false
    var problem: String?
    /// The form is open.
    var adding = false
    /// Add a person is open.
    var addingPerson = false
    /// All an approval covers is open, on the approve screen.
    var showingDetails = false
    /// Setting it up from here, and what its owner does since (docs/server-setup.md).
    var owner: ServerOwner?
    @ObservationIgnored let tunnel = ServerTunnel()
    /// Where strut's steps ask for a closer look; new each time strut gets the code.
    @ObservationIgnored var lookDoor: LookDoor?
    /// strut has the code, at the tunnel's port of now.
    @ObservationIgnored var given = false
    @ObservationIgnored var settling = false
    /// Said once each time Peel runs, not each time it connects.
    @ObservationIgnored var saidItEnds: String?
    /// The connecting under way, and which one it is: an older one's end changes nothing.
    @ObservationIgnored var opening: Task<Void, Never>?

    /// Detaches the tunnel process for parallel shutdown without waiting.
    func detachForClose() -> Process? {
        opening?.cancel()
        opening = nil
        let running = tunnel?.detachForStop()
        lookDoor = nil
        owner?.close()
        owner = nil
        given = false
        publicKey = nil
        code = nil
        status = .connecting
        app = nil
        offersApp = false
        problem = nil
        adding = false
        addingPerson = false
        showingDetails = false
        return running
    }

    func close() {
        if let running = detachForClose() {
            endProcesses([running], sigtermTimeout: 2, sigkillTimeout: 1)
        }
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
        // `own` stays: a request approved there may still have to go out.
        runApprovals.door = nil
        // Nothing may give strut its port any more. It ends once strut forgot that one.
        server.tunnel?.retire()
        server.owner?.disconnected()
        server.given = false
        readServerOwner()
        let found = Result { try KeptServer.existing(in: profile.server) }
        // None given: strut has none either.
        if case .success(let none) = found, none?.code == nil { server.tunnel?.stop(); return }
        server.opening?.cancel()
        guard takesServer, let tunnel = server.tunnel, let kept = try? found.get(), let code = kept.code.flatMap(ServerCode.init) else {
            // No tunnel now. strut may have the code from the last time, at a
            // port any program could have since.
            return forgetPort()
        }
        server.code = code
        server.status = .connecting
        server.problem = nil
        // Still starting: again once it runs (`lookForMemory`).
        guard let strut = memoryServer, let owner = server.owner else { tunnel.stop(); return }
        // Whether it was set up here can't be read now: strut has no server until it can.
        if owner.setup == nil, let problem = owner.problem {
            server.status = .silent
            server.problem = problem
            return forgetPort(then: .seconds(10))
        }
        let client = AutomationsClient(server: strut)
        // It should not: a moment, then once more. Its port is free for any
        // program now, so nothing is asked there, and strut forgets it.
        tunnel.onEnd = { [weak self] in
            self?.server.opening?.cancel()
            self?.server.owner?.disconnected()
            self?.server.given = false
            self?.server.status = .silent
            self?.runApprovals.door = nil
            self?.server.opening = Task {
                try? await client.removeServer()
                // Something else connects by now.
                guard !Task.isCancelled else { return }
                self?.connectServer(in: .seconds(5))
            }
        }
        server.opening = Task {
            do {
                // The port of the last time, likewise.
                try await client.removeServer()
                let port = try await tunnel.start(kept, code)
                guard !Task.isCancelled else { return }
                owner.opened(code, port: port)
                try await settleServer()
                server.app = try await client.serverApp(named: code.app)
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
                    var waits = answer != .connected
                    switch answer {
                    case .connected:
                        waits = await !owner.connected()
                        guard !Task.isCancelled else { return }
                        try await settleServer()
                    case .silent: owner.noAnswer()
                    case .refused: break
                    }
                    // Away this long, two minutes or more: the tunnel itself may be stuck. A new one.
                    silent = answer == .silent ? silent + 1 : 0
                    if silent == 12 { return connectServer() }
                    try await Task.sleep(for: .seconds(waits ? 10 : 60))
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

    /// strut forgets the server, and only then the tunnel ends: any program can
    /// have its port after that. Tried again until strut did, and `then` to connect.
    private func forgetPort(then again: Duration? = nil) {
        guard let strut = memoryServer else {
            server.tunnel?.stop()
            if let again { connectServer(in: again) }
            return
        }
        server.opening = Task {
            let forgot = (try? await AutomationsClient(server: strut).removeServer()) != nil
            // A later one has the tunnel now.
            guard !Task.isCancelled else { return }
            if forgot { server.tunnel?.stop() }
            if let wait = again ?? (forgot ? nil : .seconds(10)) { connectServer(in: wait) }
        }
    }

    /// Keeps the code the server gave. Nil when done; else why not.
    func addServer(_ text: String) -> String? {
        guard let code = ServerCode(text) else { return String(localized: "That is not a whole code. Copy it again.") }
        guard let profile else { return String(localized: "Peel's account is not open.") }
        // One set up here takes no code this way, not even while it can't be read.
        readServerOwner()
        if let owner = server.owner, owner.setup != nil || owner.problem != nil {
            return owner.problem ?? String(localized: "Remove your server first.")
        }
        do {
            try runApprovals.set(code.approval, server: code.server)
            try KeptServer.read(in: profile.server).with(code: text).keep(in: profile.server)
        } catch let problem as RunProblem {
            return problem.description
        } catch {
            return PeelError.noted(error, couldNot: String(localized: "keep the code"))
        }
        server.adding = false
        server.offersApp = code.app != nil
        // What the code before it offered.
        if addingApp.place == .server, !addingApp.working { addingApp.close() }
        // An hour, and a question, were for the one before.
        serverLooks.change()
        connectServer()
        return nil
    }

    /// Which model the answer to `ask` goes to: a coding agent or a model
    /// picked for the turn, or the connected model.
    private func reader(of ask: LookAsk) -> String? {
        if let agent = ask.agent {
            let known = ["claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "goose": "Goose", "opencode": "OpenCode"]
            return TextLine.clean([known[agent] ?? agent, ask.model.map { "(\($0))" }].compactMap { $0 }.joined(separator: " "), max: 100)
        }
        let connection = self.agent?.connection
        if var picked = ask.model {
            // Jamie's app names the provider too: `anthropic/claude-…`.
            if let own = connection.map({ $0.provider.id + "/" }), picked.hasPrefix(own) { picked.removeFirst(own.count) }
            if picked != connection?.model { return TextLine.clean(connection?.provider.modelName(picked) ?? picked, max: 100) }
        }
        return connection.map { "\($0.provider.modelName($0.model)) (\($0.provider.name))" }
    }

    // MARK: One set up from here

    /// Reads what is kept of a server set up here; again while there is none.
    func readServerOwner() {
        guard let profile, server.owner?.setup == nil else { return }
        server.owner = ServerOwner(profile)
    }

    /// strut gets the code, and the app is added, once the person approved
    /// what the server may do: whoever does it first, the tunnel's own turn or
    /// Approve.
    private func settleServer() async throws {
        guard !server.settling, let owner = server.owner, let code = server.code, owner.allows(code), let strut = memoryServer,
              let port = server.tunnel?.port else { return }
        server.settling = true
        defer { server.settling = false }
        let client = AutomationsClient(server: strut)
        if !server.given {
            try await client.setServer(code, port: port)
            let looks = serverLooks
            looks.reader = { [weak self] in self?.reader(of: $0) }
            let door = try await LookDoor { [weak looks] in await looks?.answer($0) ?? Data() }
            try await client.useLookDoor(door)
            server.lookDoor = door
            // Another tunnel meanwhile: it tells strut of its own port.
            guard server.owner === owner, server.tunnel?.port == port else { return }
            server.given = true
        }
        offerApprovals(code, port: port)
        if owner.setup?.stage == .app {
            // The server is fine without it: the tunnel stays, and it is tried again with the next look.
            do {
                let file = try owner.waitingApp()
                let app = try await client.readApp(file)
                if !app.isHere { try await client.addApp(file, app) }
                guard server.owner === owner else { return }
                try owner.addedApp(file)
                server.app = try await client.serverApp()
                server.problem = nil
                refreshApps(force: true)
            } catch {
                guard server.owner === owner, !Task.isCancelled else { return }
                server.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
            }
        }
        if server.saidItEnds == nil, let setup = owner.setup, setup.stage == .done, setup.needsRenewal(), let ends = setup.ends {
            let words = String(localized: "Your server: \(ServerWords.ends(ends)). Renew it in Account › Connections.")
            server.saidItEnds = words
            notice = words
        } else if let said = server.saidItEnds, owner.setup?.needsRenewal() != true {
            // Renewed: its notice goes, and only its own.
            server.saidItEnds = nil
            if notice == said { notice = nil }
        }
    }

    /// Its requests are approved through the tunnel: with the key it obeys, when it was set up here.
    private func offerApprovals(_ code: ServerCode, port: Int) {
        runApprovals.door = code.door(port: port)
        runApprovals.own = server.owner.flatMap { owner in
            owner.setup.map { RunApprovals.Own(store: $0.store(through: nil), keeper: owner.approvalKeeper) { [weak owner] in owner?.noteApproved($0) } }
        }
    }

    /// Set up a server: makes the line from the app that was picked. Nil when done; else why not.
    func startServer(at typed: String) -> String? {
        readServerOwner()
        guard let app = addingApp.app, let file = addingApp.sets, let owner = server.owner, server.code == nil else {
            return ServerProblem.noFile.description
        }
        guard let place = ServerPlace(typed) else { return ServerProblem.badAddress.description }
        do {
            try owner.start(app, addingApp.file, sets: file, at: place)
        } catch {
            return PeelError.noted(error, couldNot: String(localized: "make the line"))
        }
        addingApp.close()
        return nil
    }

    /// The code the line ended with. Nil when it is kept; else why not.
    func takeServerCode(_ text: String) -> String? {
        do { try server.owner?.take(code: text) } catch { return PeelError.noted(error) }
        // It may be set up anew under the same name: no hour, and no question, goes on with it.
        serverLooks.change()
        connectServer()
        return nil
    }

    /// What the owner does with Touch ID, and what follows from it.
    func asServerOwner(_ body: @MainActor (ServerOwner) async -> Bool) async -> Bool {
        guard let owner = server.owner else { return false }
        let done = await body(owner)
        guard server.owner === owner else { return false }
        do { try await settleServer() } catch {
            server.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
        }
        return done
    }

    /// Back to the line: the server no longer knows this Mac, or never answered.
    func showServerLine() {
        do { try server.owner?.showLine() } catch { server.problem = PeelError.noted(error) }
    }

    /// Leaves an update of its app, or the line shown again.
    func leaveServerUpdate() {
        do { _ = try server.owner?.cancel() } catch { server.problem = PeelError.noted(error) }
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
            // While the tunnel is there to tell it through. No look, and no question, until it is gone.
            await serverLooks.leave()
            defer { serverLooks.close() }
            try await AutomationsClient(server: strut).removeServer()
            // What may be approved there first: the next one may be anyone's.
            try runApprovals.remove()
            // Then the code: one left with no setup beside it would pass for a server connected by hand.
            try profile.server.delete()
            try server.owner?.forget()
            runApprovals.own = nil
            runApprovals.door = nil
            server.close()
            readServerOwner()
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

/// What Peel says of a server set up from here.
enum ServerWords {
    static func ends(_ date: Date, now: Date = Date()) -> String {
        guard date > now else { return String(localized: "Ended") }
        let days = Int((date.timeIntervalSince(now) / 86_400).rounded(.up))
        return String(localized: "Ends in \(days) days")
    }

    /// What Remove leaves behind: only this Mac's key takes anyone else out.
    /// `listed` where the people are on screen, each with their own Remove.
    static func removing(_ setup: ServerSetup?, listed: Bool) -> String {
        if setup?.people.isEmpty == false, !listed { return String(localized: "People you let in can still use it.") }
        if setup?.people.isEmpty == false { return String(localized: "People you let in can still use it. Remove them first.") }
        if setup?.notOutYet.isEmpty == false { return String(localized: "Someone you removed may still get in.") }
        return String(localized: "This Mac can't reach it any more. Its app stays in Apps.")
    }
}
