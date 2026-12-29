import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// Account › Connections › Private server: the person's own servers, whose
/// apps run on Peel's strut. Peel keeps a tunnel to each open while its
/// account is (docs/server-tunnel.md).
@MainActor @Observable
final class ServersState {
    /// In the order they were added.
    var all: [ServerState] = []
    /// What the person gives a server, made when the form opens: this Mac's
    /// key for the tunnel and, after a colon, the one it approves with. The
    /// same for all of them.
    var publicKey: String?
    /// The form for another one is open.
    var adding = false
    var problem: String?
    /// Which there are, and which one each app reaches, as kept; nil until it was read.
    @ObservationIgnored var kept: ServerList?
    /// What strut had of the last time is gone, since it started.
    @ObservationIgnored var isClear = false
    /// Where strut's steps ask for a closer look at any of them.
    @ObservationIgnored var lookDoor: LookDoor?
    /// The apps for a server strut has, as last read.
    @ObservationIgnored var installed: [ServerApp] = []
    /// Apps going from one server to another: they reach none meanwhile.
    @ObservationIgnored var moving: Set<String> = []
    @ObservationIgnored var again: Task<Void, Never>?
    @ObservationIgnored private var last: Task<Void, Never>?

    /// One change at a time to what strut knows of the servers, each to its
    /// end: two at once could leave an app with another's, or with a port
    /// that is nobody's any more. `body` looks at how things are by then.
    func inTurn(_ body: @escaping @MainActor () async throws -> Void) async throws {
        let before = last
        let mine = Task {
            await before?.value
            try await body()
        }
        last = Task { _ = try? await mine.value }
        try await mine.value
    }

    /// The server `package` reaches, while it is here.
    func reached(by package: String) -> ServerState? {
        kept?.server(of: package).flatMap { one in all.first { $0.id == one.id } }
    }

    func close() {
        all.forEach { $0.close() }
        all = []
        again?.cancel()
        again = nil
        kept = nil
        isClear = false
        lookDoor = nil
        installed = []
        moving = []
        publicKey = nil
        adding = false
        problem = nil
    }
}

/// One of them, with a tunnel, an app and approvals of its own.
@MainActor @Observable
final class ServerState: Identifiable {
    enum Status { case connecting, connected, refused, silent }

    /// Where its items are kept (`ServerList`).
    let id: String
    /// Approving there, and the assistant looking closer.
    let run: RunServer
    var code: ServerCode?
    var status = Status.connecting
    /// The app that reaches it.
    var app: ServerApp?
    /// Its app is here and reaches another server, `name`, or none.
    var elsewhere: (app: ServerApp, name: String?)?
    /// The code just pasted names an app: offered once, where the server shows, when it answers.
    var offersApp = false
    var problem: String?
    /// New code is open.
    var renewing = false
    /// Add a person is open.
    var addingPerson = false
    /// All an approval covers is open, on the approve screen.
    var showingDetails = false
    /// Setting it up from here, and what its owner does since (docs/server-setup.md).
    var owner: ServerOwner?
    @ObservationIgnored let tunnel = ServerTunnel()
    /// The apps strut has the code for, at the tunnel's port of now.
    @ObservationIgnored var given: Set<String> = []
    @ObservationIgnored var settling = false
    /// Said once each time Peel runs, not each time it connects.
    @ObservationIgnored var saidItEnds: String?
    /// The connecting under way, and which one it is: an older one's end changes nothing.
    @ObservationIgnored var opening: Task<Void, Never>?

    init(_ run: RunServer) { (id, self.run) = (run.id, run) }

    /// What the person knows it by: its name, and before it has one, where it is.
    var name: String { run.name ?? owner?.setup?.place ?? String(localized: "Private server") }

    func close() {
        opening?.cancel()
        opening = nil
        run.door = nil
        tunnel?.stop()
        owner?.close()
        owner = nil
        given = []
        code = nil
    }
}

extension AppModel {
    var servers: ServersState { macAgent.servers }

    /// Whether a server can be added: this build has the tunnel, and the
    /// strut its app would run on is this Mac's.
    var takesServer: Bool { ServerTunnel.isBundled && brain == .thisMac && hasOwnStrut }

    /// This Mac's keys for its servers, kept from the first time they show.
    func prepareServer() {
        do {
            guard let profile else { return }
            let key = try macKey(in: profile).publicKey()
            // Without the second it can still look.
            servers.publicKey = key
            servers.publicKey = try "\(key):\(runApprovals.makeKey().hex)"
        } catch {
            servers.problem = PeelError.noted(error, couldNot: String(localized: "make this Mac's key"))
        }
    }

    /// This Mac's key for the tunnels. Before there is a server it is where the first one's code will be.
    private func macKey(in profile: Profile) throws -> KeptServer {
        let ids = servers.all.map(\.id)
        return try KeptServer.macKey(in: profile.server(ids.first ?? ""), ids.dropFirst().map(profile.server))
    }

    /// Kept first, held after: what an app reaches now is what the next launch reads.
    private func keepServers(_ change: (inout ServerList) -> Void) throws {
        guard let profile, var next = servers.kept else { return }
        change(&next)
        guard next != servers.kept else { return }
        try next.write(to: profile.servers)
        servers.kept = next
    }

    /// Opens the tunnel to each kept server and tells strut where it is: each time strut starts.
    func connectServers() {
        guard let profile else { return }
        servers.again?.cancel()
        servers.isClear = false
        if servers.kept == nil {
            do {
                let kept = try ServerList.read(profile.servers)
                servers.kept = kept
                for id in kept.servers.map(\.id) {
                    let server = ServerState(runApprovals.server(id, in: profile)), owner = ServerOwner(profile, id)
                    server.owner = owner
                    servers.all.append(server)
                    // One that was being added or removed when Peel quit: nothing is left of it.
                    if case .nothing = KeptServer.find(in: profile.server(id)), owner.setup == nil, owner.problem == nil { drop(server) }
                }
                servers.problem = nil
            } catch {
                // As a Mac that wakes locked: strut forgets them all, and it is tried again until it isn't.
                servers.problem = PeelError.noted(error, couldNot: String(localized: "read your servers"))
                servers.again = Task {
                    if let strut = memoryServer { try? await AutomationsClient(server: strut).forgetServers([]) }
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled else { return }
                    connectServers()
                }
                return
            }
        }
        servers.all.forEach(connectServer)
    }

    /// Opens the tunnel to `server`, if it has a code, and tells strut where it is.
    func connectServer(_ server: ServerState) {
        guard let profile else { return }
        // `own` stays: a request approved there may still have to go out.
        server.run.door = nil
        // Nothing may give strut its port any more. It ends once strut forgot that one.
        server.tunnel?.retire()
        server.owner?.disconnected()
        server.given = []
        let found = KeptServer.find(in: profile.server(server.id))
        // A Mac that wakes for a moment with its lid closed is locked: tried again until it isn't.
        if case .unread = found {
            server.opening?.cancel()
            server.status = .silent
            return forgetPort(of: server, then: .seconds(10))
        }
        readServerOwner(server)
        server.opening?.cancel()
        // None given yet.
        if case .nothing = found { return forgetPort(of: server) }
        guard takesServer, let tunnel = server.tunnel, case .server(let kept, let code) = found else {
            // No tunnel now. strut may have the code from the last time, at a
            // port any program could have since.
            return forgetPort(of: server)
        }
        server.code = code
        server.run.name = servers.kept?[server.id]?.name ?? code.server
        server.status = .connecting
        server.problem = nil
        // Still starting: again once it runs (`lookForMemory`).
        guard let strut = memoryServer, let owner = server.owner else { tunnel.stop(); return }
        // Whether it was set up here can't be read now: strut has no server until it can.
        if owner.setup == nil, let problem = owner.problem {
            server.status = .silent
            server.problem = problem
            return forgetPort(of: server, then: .seconds(10))
        }
        let client = AutomationsClient(server: strut)
        // It should not: a moment, then once more. Its port is free for any
        // program now, so nothing is asked there, and strut forgets it.
        tunnel.onEnd = { [weak self, weak server] in
            guard let self, let server else { return }
            server.opening?.cancel()
            server.owner?.disconnected()
            server.given = []
            server.status = .silent
            server.run.door = nil
            server.opening = Task {
                try? await self.forget(server, on: client)
                // Something else connects by now.
                guard !Task.isCancelled else { return }
                self.connectServer(server, in: .seconds(5))
            }
        }
        server.opening = Task {
            do {
                // The port of the last time, likewise.
                try await forget(server, on: client)
                try Task.checkCancellation()
                let port = try await tunnel.start(kept, code)
                guard !Task.isCancelled else { return }
                owner.opened(code, port: port)
                try await readServerApps(client)
                try await settleServer(server)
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
                        // One added or removed elsewhere meanwhile, in strut's own pages say.
                        try? await readServerApps(client)
                        try await settleServer(server)
                    case .silent: owner.noAnswer()
                    case .refused: break
                    }
                    // Away this long, two minutes or more: the tunnel itself may be stuck. A new one.
                    silent = answer == .silent ? silent + 1 : 0
                    if silent == 12 { return connectServer(server) }
                    try await Task.sleep(for: .seconds(waits ? 10 : 60))
                }
            } catch {
                guard !Task.isCancelled else { return }
                server.status = .silent
                server.problem = PeelError.noted(error, couldNot: String(localized: "connect to your server"))
                connectServer(server, in: .seconds(10))
            }
        }
    }

    /// Tries again after `wait`, unless something else does before.
    private func connectServer(_ server: ServerState, in wait: Duration) {
        server.opening = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            connectServer(server)
        }
    }

    /// No app has `server` any more, nor, since strut started, any server of the last time.
    private func forget(_ server: ServerState, on client: AutomationsClient) async throws {
        try await servers.inTurn { [self, servers] in
            guard let kept = servers.kept else { return }
            if !servers.isClear {
                servers.lookDoor = nil
                try await client.forgetServers(kept.servers.flatMap(\.apps))
                // Before there can be another: an app from before is the one server's.
                try await readServerApps(client)
                servers.isClear = true
            }
            try await client.removeServer(from: servers.kept?.apps(of: server.id) ?? [])
        }
    }

    /// strut forgets the server, and only then the tunnel ends: any program can
    /// have its port after that. Tried again until strut did, and `then` to connect.
    private func forgetPort(of server: ServerState, then again: Duration? = nil) {
        guard let strut = memoryServer else {
            server.tunnel?.stop()
            if let again { connectServer(server, in: again) }
            return
        }
        server.opening = Task {
            let forgot = (try? await forget(server, on: AutomationsClient(server: strut))) != nil
            // A later one has the tunnel now.
            guard !Task.isCancelled else { return }
            if forgot { server.tunnel?.stop() }
            if let wait = again ?? (forgot ? nil : .seconds(10)) { connectServer(server, in: wait) }
        }
    }

    /// What became of a code the person pasted.
    enum CodeTaken {
        case kept
        /// Another server here goes by its name: the person says what to call this one.
        case nameTaken
        case refused(String)

        /// What its form shows next: a problem, and whether it asks for a name.
        var asked: (problem: String?, naming: Bool) {
            switch self {
            case .kept: (nil, false)
            case .nameTaken: (nil, true)
            case .refused(let problem): (problem, false)
            }
        }
    }

    /// Keeps the code a server gave: one more server, or with `server` its next code.
    func addServer(_ text: String, name: String? = nil, for server: ServerState? = nil) -> CodeTaken {
        guard let code = ServerCode(text) else { return .refused(String(localized: "That is not a whole code. Copy it again.")) }
        guard let profile, servers.kept != nil, server != nil || takesAnother else {
            return .refused(String(localized: "Peel is still starting. Try again in a moment."))
        }
        // One set up here takes no code this way, not even while it can't be read.
        if let server {
            readServerOwner(server)
            if let owner = server.owner, owner.setup != nil || owner.problem != nil {
                return .refused(owner.problem ?? String(localized: "Remove your server first."))
            }
        }
        return take(code, name: name, for: server) { [self] server in
            let item = profile.server(server.id)
            var before: String?
            if case .server(_, let old) = KeptServer.find(in: item) { before = old.server }
            try server.run.set(code.approval, server: code.server, before: before)
            try KeptServer.read(in: item).with(code: text).keep(in: item)
            servers.adding = false
            server.renewing = false
            server.offersApp = code.app != nil
            // What the code before it offered.
            if addingApp.place == .server(server.id), !addingApp.working { addingApp.close() }
        }
    }

    /// The code the line of a server set up here ended with.
    func takeServerCode(_ text: String, name: String? = nil, for server: ServerState) -> CodeTaken {
        guard let code = ServerCode(text) else { return .refused(String(localized: "That is not a whole code. Copy it again.")) }
        return take(code, name: name, for: server) { try $0.owner?.take(code: text) }
    }

    /// `code` for `server`, or for one more: refused or kept by `keep`, then connected.
    private func take(_ code: ServerCode, name: String?, for server: ServerState?, keep: (ServerState) throws -> Void) -> CodeTaken {
        if let problem = clash(code, with: server) { return .refused(problem) }
        let given = name ?? server.flatMap { servers.kept?[$0.id]?.name }
        guard let called = freeName(given ?? code.server, for: server) else { return .nameTaken }
        do {
            let taking = try server ?? newServer()
            do {
                try keep(taking)
                try keepServers { $0.rename(taking.id, called == code.server ? nil : called) }
            } catch {
                if server == nil { drop(taking) }
                throw error
            }
            // An hour, and a question, were for the one before.
            taking.run.looks.change()
            connectServer(taking)
            return .kept
        } catch {
            // What is wrong with the code, in its own words.
            if error is RunProblem || error is ServerProblem { return .refused(PeelError.noted(error)) }
            return .refused(PeelError.noted(error, couldNot: String(localized: "keep the code")))
        }
    }

    /// Whether there can be one more now: only once the apps of the one there is are known as its own.
    private var takesAnother: Bool { servers.kept != nil && (servers.all.isEmpty || servers.isClear) }

    /// Why `code` can't be for `server`, or for a new one: another here is that very
    /// server, or one that would take what is approved for it.
    private func clash(_ code: ServerCode, with server: ServerState?) -> String? {
        for other in servers.all where other !== server {
            if other.code?.signKey == code.signKey { return String(localized: "You already have this server: \(other.name).") }
            // One permission may name several servers: what is signed counts only on the one it is for.
            if other.code.map({ $0.server == code.server }) ?? true, other.run.isMistakable(for: code.server, code.approval) {
                return String(localized: "You already have a server named \(code.server) from the same organization.")
            }
        }
        return nil
    }

    /// `name` as one line, or nil when another server here has it.
    private func freeName(_ name: String, for server: ServerState?) -> String? {
        let name = TextLine.clean(name, max: 40)
        let taken = servers.all.contains { $0 !== server && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return name.isEmpty || taken ? nil : name
    }

    /// A place for one more, with this Mac's key in it. Listed before anything
    /// is kept there: what is nowhere on the list would never be removed.
    private func newServer() throws -> ServerState {
        guard let profile, servers.kept != nil else { throw PeelError(String(localized: "Peel is still starting. Try again in a moment.")) }
        let key = try macKey(in: profile)
        var id = ""
        try keepServers { id = $0.add() }
        let server = ServerState(runApprovals.server(id, in: profile))
        servers.all.append(server)
        do { try key.keep(in: profile.server(id)) } catch {
            drop(server)
            throw error
        }
        server.owner = ServerOwner(profile, id)
        return server
    }

    /// Nothing came of adding it. This Mac's key stays, for the next try.
    private func drop(_ server: ServerState) {
        servers.all.removeAll { $0 === server }
        try? runApprovals.remove(server.id, andKey: false)
        try? server.owner?.forget()
        if !server.id.isEmpty { try? profile?.server(server.id).delete() }
        try? keepServers { $0.remove(server.id) }
        server.close()
    }

    /// Which model the answer to `ask` goes to: a coding agent or a model
    /// picked for the turn, or the connected model.
    private func reader(of ask: LookAsk) -> String? {
        if let agent = ask.agent {
            let known = ["claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "antigravity": "Google Antigravity", "goose": "Goose", "opencode": "OpenCode"]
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

    /// Set up a server: makes the line from the app that was picked. Nil when done; else why not.
    func startServer(at typed: String) -> String? {
        guard let app = addingApp.app, let file = addingApp.sets else { return ServerProblem.noFile.description }
        guard let place = ServerPlace(typed) else { return ServerProblem.badAddress.description }
        guard takesAnother else { return String(localized: "Peel is still starting. Try again in a moment.") }
        do {
            let server = try newServer()
            do {
                try server.owner?.start(app, addingApp.file, sets: file, at: place)
                // Picked for this server: its own, unless it reaches another. Not a copy that
                // is here and is not the one picked: that may be anyone's.
                let isFree = app.isHere && servers.reached(by: app.package) == nil
                try keepServers { if isFree { $0.use(app.package, on: server.id) } else { $0.note(app.package, for: server.id) } }
            } catch {
                drop(server)
                throw error
            }
            addingApp.close()
            // No code yet: strut forgets what it had of the last time, so that there can be another.
            connectServer(server)
            return nil
        } catch {
            return PeelError.noted(error, couldNot: String(localized: "make the line"))
        }
    }

    /// Reads what is kept of `server`, if it was set up here; again while there is none.
    func readServerOwner(_ server: ServerState) {
        guard let profile, server.owner?.setup == nil else { return }
        server.owner = ServerOwner(profile, server.id)
    }

    /// strut gets the code, and the app is added, once the person approved
    /// what the server may do: whoever does it first, the tunnel's own turn or
    /// Approve.
    private func settleServer(_ server: ServerState) async throws {
        guard !server.settling, let owner = server.owner, let code = server.code, owner.allows(code), let strut = memoryServer,
              let port = server.tunnel?.port else { return }
        server.settling = true
        defer { server.settling = false }
        let client = AutomationsClient(server: strut)
        try await openLookDoor(client)
        try await giveServer(server)
        // Another tunnel meanwhile: it tells strut of its own port.
        guard server.owner === owner, server.tunnel?.port == port else { return }
        offerApprovals(server, code, port: port)
        // An app that is here and reaches another server stays there, until the person says otherwise (`useApp`).
        if let setup = owner.setup, setup.stage == .app, !isElsewhere(setup.package, than: server) {
            // The server is fine without it: the tunnel stays, and it is tried again with the next look.
            do {
                let file = try owner.waitingApp()
                let app = try await client.readApp(file)
                try await moveApp(app.package, to: server, on: client) { if !app.isHere { try await client.addApp(file, app) } }
                guard server.owner === owner else { return }
                try owner.addedApp(file)
                try await readServerApps(client)
                try await giveServer(server)
                server.problem = nil
                refreshApps(force: true)
            } catch {
                guard server.owner === owner, !Task.isCancelled else { return }
                server.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
            }
        }
        if server.saidItEnds == nil, let setup = owner.setup, setup.stage == .done, setup.needsRenewal(), let ends = setup.ends {
            let words = String(localized: "\(server.name): \(ServerWords.ends(ends)). Renew it in Account › Connections.")
            server.saidItEnds = words
            notice = words
        } else if let said = server.saidItEnds, owner.setup?.needsRenewal() != true {
            // Renewed: its notice goes, and only its own.
            server.saidItEnds = nil
            if notice == said { notice = nil }
        }
    }

    /// Its requests are approved through the tunnel: with the key it obeys, when it was set up here.
    private func offerApprovals(_ server: ServerState, _ code: ServerCode, port: Int) {
        server.run.door = code.door(port: port)
        server.run.own = server.owner.flatMap { owner in
            owner.setup.map { RunServer.Own(store: $0.store(through: nil), keeper: owner.approvalKeeper) { [weak owner] in owner?.noteApproved($0) } }
        }
    }

    /// strut's steps can ask about any server, through one door.
    private func openLookDoor(_ client: AutomationsClient) async throws {
        try await servers.inTurn { [weak self, servers, runApprovals, serverDoes] in
            guard servers.lookDoor == nil, servers.all.contains(where: { $0.tunnel?.port != nil }) else { return }
            runApprovals.reader = { [weak self] in self?.reader(of: $0) }
            let door = try await LookDoor(does: { [weak serverDoes] in await serverDoes?.answer($0) ?? Data() }) { [weak runApprovals] in
                await runApprovals?.answer($0) ?? Data()
            }
            try await client.useLookDoor(door)
            servers.lookDoor = door
        }
    }

    // MARK: Their apps

    /// strut gets `server` for each app that reaches it, and for no other, at the tunnel's port of now.
    func giveServer(_ server: ServerState) async throws {
        guard let owner = server.owner, let code = server.code, owner.allows(code), let strut = memoryServer, let port = server.tunnel?.port else { return }
        let client = AutomationsClient(server: strut)
        for package in servers.kept?.apps(of: server.id) ?? [] {
            try await servers.inTurn { [servers] in
                guard server.owner === owner, server.code == code, server.tunnel?.port == port, !server.given.contains(package),
                      !servers.moving.contains(package), servers.kept?.server(of: package)?.id == server.id else { return }
                try await client.setServer(code, port: port, for: package)
                if server.tunnel?.port == port { server.given.insert(package) }
            }
        }
    }

    /// The app `server`'s code names. Not for one set up from here: its code is the server's own word.
    func named(by server: ServerState) -> String? { server.owner?.setup == nil ? server.code?.app : nil }

    /// `package` is here and reaches another server than `server`.
    private func isElsewhere(_ package: String, than server: ServerState) -> Bool {
        guard let user = servers.reached(by: package), user !== server else { return false }
        return servers.installed.contains { $0.package == package }
    }

    /// Looks up which app each server has.
    func readServerApps(_ client: AutomationsClient) async throws {
        let installed = try await client.serverApps()
        servers.installed = installed
        try keepServers { $0.adopt(installed.map(\.package)) }
        guard let kept = servers.kept else { return }
        for server in servers.all {
            let mine = installed.filter { kept.server(of: $0.package)?.id == server.id }, named = named(by: server)
            // Of several, the one its code names.
            server.app = mine.first { $0.digest == named } ?? mine.first
            // With a code that names one, only that very one: another by its name may be anyone's.
            let other = server.app != nil ? nil : installed.first {
                named == nil ? kept[server.id]?.apps.contains($0.package) == true : $0.digest == named
            }
            server.elsewhere = other.map { ($0, servers.reached(by: $0.package)?.name) }
        }
    }

    /// `package` reaches `server` once `change` is done, and none until then:
    /// the server it reached is taken from it first, on the list too, as Peel may
    /// quit meanwhile. If that fails, it gets it back only while it is what it
    /// was: what goes in later may be another's.
    func moveApp(_ package: String, to server: ServerState, on client: AutomationsClient, _ change: () async throws -> Void) async throws {
        guard servers.moving.insert(package).inserted else { throw PeelError(String(localized: "Its app is being added. Try again in a moment.")) }
        let before = servers.reached(by: package).flatMap { $0 === server ? nil : $0 }
        var was: String?
        do {
            if let before {
                was = try await client.serverApps().first { $0.package == package }?.digest
                try await servers.inTurn {
                    before.given.remove(package)
                    try await client.removeServer(from: [package])
                }
                try keepServers { $0.leave(package) }
            }
            try await change()
            // Removed meanwhile, or the account closed.
            guard servers.all.contains(where: { $0 === server }) else { throw PeelError(String(localized: "Your server doesn't answer.")) }
            try keepServers { $0.use(package, on: server.id) }
            servers.moving.remove(package)
        } catch {
            if let before {
                let now = error is AutomationsClient.Unsure ? nil : try? await client.serverApps().first { $0.package == package }?.digest
                servers.moving.remove(package)
                // Not when it was removed meanwhile: the next server may have its place.
                if let now, now == was, servers.all.contains(where: { $0 === before }) {
                    try? keepServers { $0.use(package, on: before.id) }
                    try? await giveServer(before)
                }
            }
            servers.moving.remove(package)
            throw error
        }
    }

    /// Use here: the app that is here already reaches `server` from now on.
    /// When it was set up with another version, that one shows first, to replace it.
    func useApp(on server: ServerState) async {
        guard let app = server.elsewhere?.app, let strut = memoryServer else { return }
        if let owner = server.owner, owner.setup?.stage == .app {
            return await readApp(from: .server(server.id), couldNot: String(localized: "add the app")) { try owner.waitingApp() }
        }
        let client = AutomationsClient(server: strut)
        do {
            try await moveApp(app.package, to: server, on: client) {}
            try await readServerApps(client)
            try await giveServer(server)
            server.problem = nil
        } catch {
            server.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
        }
    }

    // MARK: What the person does with one

    /// What the owner does with Touch ID, and what follows from it.
    func asServerOwner(_ server: ServerState, _ body: @MainActor (ServerOwner) async -> Bool) async -> Bool {
        guard let owner = server.owner else { return false }
        let done = await body(owner)
        guard server.owner === owner else { return false }
        do { try await settleServer(server) } catch {
            server.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
        }
        return done
    }

    /// Back to the line: the server no longer knows this Mac, or never answered.
    func showServerLine(_ server: ServerState) {
        do { try server.owner?.showLine() } catch { server.problem = PeelError.noted(error) }
    }

    /// Leaves an update of its app, or the line shown again.
    func leaveServerUpdate(_ server: ServerState) {
        do { _ = try server.owner?.cancel() } catch { server.problem = PeelError.noted(error) }
    }

    /// Closes the tunnel and forgets the server; with the last one, this Mac's keys too.
    func removeServer(_ server: ServerState) async {
        guard let profile else { return }
        // strut has the code too, and only a running one can forget it.
        guard let strut = memoryServer else {
            server.problem = String(localized: "Peel is still starting. Try again in a moment.")
            return
        }
        // Or it may give strut the code again.
        server.opening?.cancel()
        let client = AutomationsClient(server: strut)
        do {
            // While the tunnel is there to tell it through. No look, and no question, until it is gone.
            await server.run.looks.leave()
            defer { server.run.looks.close() }
            server.tunnel?.retire()
            try await forget(server, on: client)
            try await servers.inTurn { [servers] in
                guard servers.all.count == 1 else { return }
                try await client.forgetServers([])
                servers.lookDoor = nil
            }
            // What may be approved there first: the next one may be anyone's.
            try runApprovals.remove(server.id, andKey: servers.all.count == 1)
            // Then the code: one left with no setup beside it would pass for a server connected by hand.
            try profile.server(server.id).delete()
            try server.owner?.forget()
            try keepServers { $0.remove(server.id) }
            if addingApp.place == .server(server.id) { addingApp.close() }
            servers.all.removeAll { $0 === server }
            if servers.all.isEmpty { servers.publicKey = nil }
            server.close()
        } catch {
            connectServer(server)
            server.problem = PeelError.noted(error, couldNot: String(localized: "remove your server"))
            return
        }
        // Its app may be another's too.
        try? await readServerApps(client)
    }

    /// Its app's page, once Apps has read it.
    func appPage(of server: ServerState) -> WorkspaceApp? {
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
