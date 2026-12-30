import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// Add app (docs/add-app.md): the file the person picked, or a linked
/// server's app to run here (docs/box-apps.md), what strut read in it, and
/// adding it. One at a time, whichever button opened it.
@MainActor @Observable
final class AddAppState {
    enum Place: Equatable {
        case apps, setUp
        /// One of the person's servers, by its id.
        case server(String)
        /// A linked server's app's own page.
        case page(WorkspaceApp)
    }

    /// The button it was picked from, where its panel shows.
    var place: Place?
    var app: AppPackage?
    /// The server it sets up; nil when it sets up none.
    var sets: ServerFile?
    /// The linked server it is read from; nil for a file.
    var from: BoxLink?
    /// It is the app the private server's code names, from that server.
    var isNamed = false
    var working = false
    var problem: String?
    @ObservationIgnored var file = Data()

    /// The linked server's app it was opened on.
    var page: WorkspaceApp? {
        if case .page(let app) = place { app } else { nil }
    }

    func close() {
        place = nil
        app = nil
        sets = nil
        from = nil
        isNamed = false
        problem = nil
        file = Data()
    }
}

extension AppModel {
    var addingApp: AddAppState { macAgent.addingApp }

    /// Whether an app can be added: strut is this Mac's, and running.
    var takesApps: Bool { brain == .thisMac && hasOwnStrut && memoryServer != nil }

    /// Reads what is in `file` for the panel. Nothing is installed.
    func readApp(_ file: URL, from place: AddAppState.Place) async {
        await readApp(from: place, couldNot: String(localized: "read that file")) {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= AutomationsClient.appFileLimit else { throw PeelError(String(localized: "That file is too big.")) }
            return try Data(contentsOf: file)
        }
    }

    /// The server's code names an app that is not here.
    func namesApp(_ server: ServerState) -> Bool {
        guard let named = named(by: server) else { return false }
        return named != server.app?.digest && named != server.elsewhere?.app.digest
    }

    /// The server `app` in the panel is for: the one it was picked at, else
    /// the one it reaches, else the one whose code names it, else the only one.
    /// Nil for an app that asks for none.
    func serverFor(_ app: AppPackage) -> ServerState? {
        guard app.secrets.contains(ServerCode.secret) else { return nil }
        if case .server(let id) = addingApp.place { return servers.all.first { $0.id == id } }
        return servers.reached(by: app.package) ?? servers.all.first { named(by: $0) == app.digest }
            ?? (servers.all.count == 1 ? servers.all.first : nil)
    }

    /// The other server `app` reaches now, which it leaves for the one it is added for.
    func serverLeft(by app: AppPackage) -> ServerState? {
        guard let target = serverFor(app), let now = servers.reached(by: app.package), now !== target else { return nil }
        return now
    }

    /// The very version is here, and only has to reach the server it was picked at.
    func onlyMoves(_ app: AppPackage) -> Bool {
        guard app.isHere, let target = serverFor(app) else { return false }
        return servers.reached(by: app.package) !== target
    }

    /// Gets the app the server's code names from that server, for the
    /// panel, and no other. Nothing is installed.
    func readServerApp(_ server: ServerState) async {
        guard let code = server.code, let named = code.app else { return }
        await readApp(from: .server(server.id), named: named, couldNot: String(localized: "get the app from your server")) {
            guard let port = server.tunnel?.port else { throw PeelError(String(localized: "Your server doesn't answer.")) }
            return try await ServerTunnel.app(code, port: port)
        }
        // Another code, or none, or the connection starts over: this is nothing to show.
        if Task.isCancelled || server.code != code { addingApp.close() }
    }

    /// Shows the app the code just pasted names, once nothing else is open:
    /// again only if this is cut short.
    func offerServerApp(_ server: ServerState) async {
        guard server.offersApp, server.status == .connected else { return }
        while addingApp.working || (mainPresenter as? MenuPresenter)?.anythingOpen == true {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        if namesApp(server) { await readServerApp(server) }
        if !Task.isCancelled { server.offersApp = false }
    }

    /// Reads the app in the bytes `get` has. `named`: the one it must be.
    func readApp(from place: AddAppState.Place, named: String? = nil, couldNot: String, _ get: () async throws -> Data) async {
        guard takesApps, let strut = memoryServer, !addingApp.working else { return }
        let adding = addingApp
        adding.close()
        adding.place = place
        adding.working = true
        defer { adding.working = false }
        do {
            // Kept: what is added is what was read, whatever happens to the file.
            adding.file = try await get()
            let app = try await AutomationsClient(server: strut).readApp(adding.file, named: named)
            adding.isNamed = named != nil
            var sets: ServerFile?
            // What it sets up matters only for a server set up from here.
            if place == .setUp || serverFor(app)?.owner?.setup?.package == app.package { sets = try ServerOwner.serverFile(in: adding.file, app) }
            guard place != .setUp || sets != nil else { throw ServerProblem.noFile }
            guard place != .apps || servers.all.count < 2 || !app.secrets.contains(ServerCode.secret) || serverFor(app) != nil else {
                throw PeelError(String(localized: "Add it at its server, in Account › Connections."))
            }
            (adding.app, adding.sets) = (app, sets)
        } catch {
            adding.problem = PeelError.noted(error, couldNot: couldNot)
        }
    }

    /// Whether `app`, which `link` lists, can run on this Mac and does not
    /// yet: it was published there, and Peel's strut reaches that server.
    func offersToRunHere(_ app: WorkspaceApp, on link: BoxLink) -> Bool {
        takesApps && (app.shared || app.package != nil) && here(app) == nil
            && macAgent.peerHost.syncedServers.contains { $0.url == link.url }
    }

    /// Reads what `app` is on `link` now, for the panel. Nothing is installed.
    func readApp(_ app: WorkspaceApp, on link: BoxLink) async {
        guard offersToRunHere(app, on: link), let strut = memoryServer, !addingApp.working else { return }
        let adding = addingApp
        adding.close()
        adding.place = .page(app)
        adding.working = true
        defer { adding.working = false }
        do {
            guard let package = app.package, let file = try await boxes.package(package, on: link) else {
                adding.problem = String(localized: "\(app.title) isn't published on \(link.title) yet. Ask Jamie there to publish it.")
                return
            }
            let found = try await AutomationsClient(server: strut).readApp(file)
            guard found.package == package else {
                adding.problem = String(localized: "\(link.title) sent another app than \(app.title).")
                return
            }
            guard found.installed == nil else {
                adding.problem = String(localized: "You already have \(app.title) from somewhere else.")
                return
            }
            (adding.app, adding.from) = (found, link)
        } catch {
            adding.problem = PeelError.noted(error, couldNot: String(localized: "read \(app.title)"))
        }
    }

    /// Adds the linked server's app in the panel; the copy here then shows in
    /// its place (`refreshApps`). True once it is there.
    private func addApp(_ app: AppPackage, from link: BoxLink, on strut: MemoryServer) async -> Bool {
        let adding = addingApp
        adding.working = true
        adding.problem = nil
        defer { adding.working = false }
        do {
            try await AutomationsClient(server: strut).addApp(app, from: link.peerID)
        } catch {
            adding.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
            return false
        }
        await refreshApps(force: true)?.value
        // One that keeps its data here is another app than the server's: shown now.
        if let page = adding.page, destination == .showing(page), let mine = here(page) { destination = .showing(mine) }
        adding.close()
        return true
    }

    /// What an app here that came from a linked server, or was published to
    /// it, has in its ••• menu; nil for any other, which has none.
    func moreMenu(_ app: WorkspaceApp) -> [MenuEntry]? {
        guard let home = app.home else { return nil }
        // Its package goes whole: another app in it may keep its data here.
        let others = localApps.apps.filter { $0.package == app.package && $0.name != app.name && !$0.shared }.map(\.title)
        let subtitle = !others.isEmpty ? String(localized: "Also removes \(others.formatted()) and what you saved in it")
            : app.shared ? String(localized: "What you saved stays on \(home)")
            : String(localized: "Deletes what you saved in it on this Mac")
        return [.destructive(String(localized: "Remove from this Mac"), subtitle: subtitle,
                             confirm: String(localized: "Remove")) { Task { await self.removeApp(app) } }]
    }

    /// Takes `app`, added from a linked server, off this Mac with its
    /// package, and what its pages could spend; the server's is shown in its
    /// place.
    func removeApp(_ app: WorkspaceApp) async {
        guard let strut = memoryServer, let package = app.package, app.home != nil, !addingApp.working else { return }
        addingApp.working = true
        defer { addingApp.working = false }
        let presenter = mainPresenter as? MenuPresenter
        do {
            try await AutomationsClient(server: strut).removeApp(package)
        } catch {
            presenter?.showToast(PeelError.problem(error, couldNot: String(localized: "remove \(app.title)")))
            return
        }
        for gone in localApps.apps where gone.package == package {
            revokeWalletConnection(WalletScope.app(peer: nil, name: gone.name).key)
            if let link = server(of: gone), let there = boxes.app(on: link.url, name: gone.name) { move(gone, to: there) }
        }
        await refreshApps(force: true)?.value
        presenter?.showToast(String(localized: "Removed from this Mac"))
    }

    /// Adds the app in the panel. True once it is there.
    @discardableResult
    func addApp() async -> Bool {
        let adding = addingApp
        guard let strut = memoryServer, let app = adding.app, !adding.working else { return false }
        if let link = adding.from { return await addApp(app, from: link, on: strut) }
        let target = serverFor(app)
        // New for the server too: approved there first, then added.
        if let target, let owner = target.owner, owner.hasNews(app, adding.sets), let sets = adding.sets {
            adding.working = true
            adding.problem = nil
            defer { adding.working = false }
            // Closed meanwhile, the panel has no file any more.
            let file = adding.file
            do {
                // Or it would be approved, and then not added.
                try await AutomationsClient(server: strut).checkReplaceable(app)
                guard target.owner === owner, adding.app == app else { return false }
                try owner.update(app, file, sets: sets)
            } catch {
                guard adding.app == app else { return false }
                adding.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
                return false
            }
            adding.close()
            openAccount(.connections)
            connectServer(target)
            return true
        }
        adding.working = true
        adding.problem = nil
        defer { adding.working = false }
        let client = AutomationsClient(server: strut)
        do {
            if let target {
                let file = adding.file
                try await moveApp(app.package, to: target, on: client) { try await client.addApp(file, app) }
            } else {
                try await client.addApp(adding.file, app)
            }
        } catch {
            adding.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
            refreshApps(force: true)
            return false
        }
        // The one a server set up here still waited for.
        if let owner = target?.owner, owner.setup?.package == app.package, owner.setup?.stage == .app { try? owner.addedApp() }
        let opens = adding.isNamed
        adding.close()
        if let target {
            target.problem = nil
            do {
                try await readServerApps(client)
                try await giveServer(target)
            } catch {
                target.problem = PeelError.noted(error, couldNot: String(localized: "connect to your server"))
            }
        }
        let reading = refreshApps(force: true)
        if opens {
            await reading?.value
            // Unless the person went elsewhere meanwhile.
            if destination == .account, let page = target.flatMap(appPage) { self.destination = .app(peer: nil, name: page.name) }
        }
        return true
    }
}
