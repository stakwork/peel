import Foundation
import PeelAgent
import PeelCore
import PeelUI

/// Add app (docs/add-app.md): the file the person picked, what strut read in
/// it, and adding it. One at a time, whichever button opened it.
@MainActor @Observable
final class AddAppState {
    enum Place { case apps, server, setUp }

    /// The button it was picked from, where its panel shows.
    var place: Place?
    var app: AppPackage?
    /// The server it sets up; nil when it sets up none.
    var sets: ServerFile?
    var working = false
    var problem: String?
    @ObservationIgnored var file = Data()

    func close() {
        place = nil
        app = nil
        sets = nil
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
        guard takesApps, let strut = memoryServer, !addingApp.working else { return }
        let adding = addingApp
        adding.close()
        adding.place = place
        adding.working = true
        defer { adding.working = false }
        do {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= AutomationsClient.appFileLimit else { throw PeelError(String(localized: "That file is too big.")) }
            // Kept: what is added is what was read, whatever happens to the file.
            adding.file = try Data(contentsOf: file)
            let app = try await AutomationsClient(server: strut).readApp(adding.file)
            var sets: ServerFile?
            // What it sets up matters only for a server set up from here.
            if place == .setUp || server.owner?.setup?.package == app.package { sets = try ServerOwner.serverFile(in: adding.file, app) }
            guard place != .setUp || sets != nil else { throw ServerProblem.noFile }
            (adding.app, adding.sets) = (app, sets)
        } catch {
            adding.problem = PeelError.noted(error, couldNot: String(localized: "read that file"))
        }
    }

    /// Adds the app in the panel. True once it is there.
    @discardableResult
    func addApp() async -> Bool {
        let adding = addingApp
        guard let strut = memoryServer, let app = adding.app, !adding.working else { return false }
        // New for the server too: approved there first, then added.
        if let owner = server.owner, owner.hasNews(app, adding.sets), let sets = adding.sets {
            adding.working = true
            adding.problem = nil
            defer { adding.working = false }
            // Closed meanwhile, the panel has no file any more.
            let file = adding.file
            do {
                // Or it would be approved, and then not added.
                try await AutomationsClient(server: strut).checkReplaceable(app)
                guard server.owner === owner, adding.app == app else { return false }
                try owner.update(app, file, sets: sets)
            } catch {
                guard adding.app == app else { return false }
                adding.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
                return false
            }
            adding.close()
            openAccount(.connections)
            connectServer()
            return true
        }
        adding.working = true
        adding.problem = nil
        defer { adding.working = false }
        let client = AutomationsClient(server: strut)
        do {
            try await client.addApp(adding.file, app)
        } catch {
            adding.problem = PeelError.noted(error, couldNot: String(localized: "add the app"))
            refreshApps(force: true)
            return false
        }
        // The one a server set up here still waited for.
        if server.owner?.setup?.package == app.package, server.owner?.setup?.stage == .app { try? server.owner?.addedApp() }
        adding.close()
        server.app = try? await client.serverApp()
        refreshApps(force: true)
        return true
    }
}
