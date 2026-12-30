import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import UniformTypeIdentifiers

/// Add app…: picks an app's file, then shows what is in it to add or leave
/// (`AppModel+AddApp`). In All apps, and in Private server for its app. The
/// first one comes from the server itself when the code names it, and shows
/// without a click after the code is pasted.
struct AddAppButton: View {
    @Environment(AppModel.self) private var model
    /// The server whose app it is; nil in All apps.
    var server: ServerState?

    private var place: AddAppState.Place { server.map { .server($0.id) } ?? .apps }
    private var title: String { server?.app == nil ? String(localized: "Add app…") : String(localized: "Update app…") }

    var body: some View {
        let adding = model.addingApp
        let here = adding.place == place
        Button(action: choose) { Text(title).buttonProgress(here && adding.working && adding.app == nil) }
            .buttonStyle(.peel(.outline, size: server == nil ? .sm : .md))
            .disabled(!model.takesApps || adding.working)
            .peelPopover(isPresented: Binding(get: { here && (adding.app != nil || adding.problem != nil) },
                                              set: { if !$0, !adding.working { adding.close() } }), edge: .trailing) {
                AddAppPanel()
            }
            // Here, so that it starts over with the button its panel belongs to.
            .task(id: offers) { if offers, let server { await model.offerServerApp(server) } }
    }

    private var offers: Bool { server?.offersApp == true && server?.status == .connected }

    private func choose() {
        if let server {
            server.offersApp = false
            if server.app == nil, model.namesApp(server) {
                Task { await model.readServerApp(server) }
                return
            }
        }
        guard let file = FilePanels().open(prompt: String(localized: "Open"), multiple: false, types: [.zip])?.first else { return }
        Task { await model.readApp(file, from: place) }
    }
}

/// Run on this Mac, on a linked server's app published there
/// (docs/box-apps.md): shows what is in it, to add or leave.
struct RunHereButton: View {
    @Environment(AppModel.self) private var model
    let app: WorkspaceApp
    let link: BoxLink

    var body: some View {
        let adding = model.addingApp
        let here = adding.page?.id == app.id
        Button { Task { await model.readApp(app, on: link) } } label: {
            Text("Run on this Mac").buttonProgress(here && adding.working && adding.app == nil)
        }
        .buttonStyle(.peel(.outline, size: .sm))
        .disabled(adding.working)
        .peelPopover(isPresented: Binding(get: { here && (adding.app != nil || adding.problem != nil) },
                                          set: { if !$0, !adding.working { adding.close() } }), edge: .trailing) {
            AddAppPanel()
        }
    }
}

/// What is in the file: who it says made it, its fingerprint, what it can
/// use and what it replaces; or in a linked server's app. Then Add.
struct AddAppPanel: View {
    @Environment(AppModel.self) private var model

    private var title: String {
        if let page = model.addingApp.page { return String(localized: "Run \(page.title) on this Mac?") }
        guard let app = model.addingApp.app else { return String(localized: "Add app") }
        return app.installed == nil || app.isHere ? String(localized: "Add \(app.name)?") : String(localized: "Replace \(app.name)?")
    }

    var body: some View {
        let adding = model.addingApp
        Panel(title, close: adding.close) {
            if let app = adding.app {
                VStack(alignment: .leading, spacing: 12) {
                    // For a server set up from here, with what it would install there.
                    let news = model.serverFor(app)?.owner?.hasNews(app, adding.sets) == true ? adding.sets : nil
                    AppFacts(app: app, downloads: news?.address, from: adding.from?.title, isNamed: adding.isNamed)
                    if let _ = news {
                        Text("It installs a program on your server and an app on this Mac. Go on only if you trust who gave it to you.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let from = adding.from?.title {
                        Group {
                            if adding.page?.shared == false {
                                Text("It runs code on this Mac. Updates install by themselves and may use more. It starts empty, and what you save stays here.")
                            } else {
                                Text("It runs code on this Mac. Updates install by themselves and may use more. What you save in it stays on \(from).")
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    } else if app.isHere {
                        Text("You already have this version.")
                        leaves(app)
                    } else {
                        leaves(app)
                        if let old = app.installed {
                            Text("Replaces \(old.version ?? app.name). What it saved on this Mac is deleted.")
                                .foregroundStyle(Theme.attention)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("An app runs code on this Mac. Add it only if you trust who gave it to you.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let problem = adding.problem { ProblemText(problem) }
                }
            } else if let problem = adding.problem {
                ProblemText(problem)
            }
        } footer: {
            FormFooter(problem: nil) {
                Button(adding.app.map(canAdd) == true ? String(localized: "Cancel") : String(localized: "Close"), action: adding.close).buttonStyle(.peel(.outline, size: .sm)).disabled(adding.working)
                if let app = adding.app, canAdd(app) {
                    Button { Task { await model.addApp() } } label: {
                        Text(app.isHere ? String(localized: "Use here") : app.installed == nil ? String(localized: "Add") : String(localized: "Replace")).buttonProgress(adding.working)
                    }
                    .buttonStyle(.peel(.primary, size: .sm))
                    .disabled(adding.working)
                }
            }
        }
    }
}

extension AddAppPanel {
    private func canAdd(_ app: AppPackage) -> Bool { !app.isHere || model.onlyMoves(app) }

    /// An app works with one server at a time: which, when there are several.
    @ViewBuilder private func leaves(_ app: AppPackage) -> some View {
        if model.servers.all.count > 1, let server = model.serverFor(app) {
            Text("It will work with \(server.name).").fixedSize(horizontal: false, vertical: true)
        }
        if let other = model.serverLeft(by: app) {
            Text("It stops working with \(other.name).")
                .foregroundStyle(Theme.attention)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What an app's file says of itself: who it says made it, what it can use,
/// where its server program comes from, and its fingerprint.
struct AppFacts: View {
    let app: AppPackage
    var downloads: String?
    /// The linked server it comes from, which says who made it by listing it.
    var from: String?
    /// The private server's code names it.
    var isNamed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let about = app.about { Text(verbatim: about).fixedSize(horizontal: false, vertical: true) }
            line(String(localized: "Version"), app.version)
            if let from {
                line(String(localized: "From"), from)
                line(String(localized: "Package"), app.package)
            } else {
                line(String(localized: "Made by"), String(localized: "\(app.maker), says the file. Peel can't check."))
            }
            line(String(localized: "Contains"), contents(app))
            if !uses(app).isEmpty { line(String(localized: "Can use"), uses(app)) }
            if let downloads { line(String(localized: "Downloads from"), downloads) }
            if from == nil { fingerprint }
        }
    }

    private var fingerprint: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("Fingerprint").muted()
                Spacer()
                CopyButton(String(localized: "Copy fingerprint"), text: app.digest, iconOnly: true)
            }
            Text(verbatim: app.fingerprint)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(isNamed ? String(localized: "The same as in your code.") : String(localized: "Compare it with the one its maker gives you.")).muted()
        }
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            Text(label).muted().frame(width: downloads == nil ? 72 : 110, alignment: .leading)
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func contents(_ app: AppPackage) -> String {
        [("app", String(localized: "Apps")), ("workflow", String(localized: "Workflows")), ("step", String(localized: "Steps")),
         ("concept", String(localized: "Pages")), ("type", String(localized: "Data types"))]
            .compactMap { kind, name in app.holds[kind].map { "\(name) \($0)" } }
            .joined(separator: " · ")
    }

    private func uses(_ app: AppPackage) -> String {
        (app.secrets.map { $0 == ServerCode.secret ? String(localized: "Private server") : $0 } + app.asks.map(ask)).joined(separator: ", ")
    }

    /// What strut's manifest calls it, in words. One it adds later shows by its own name.
    private func ask(_ name: String) -> String {
        switch name {
        case "git": String(localized: "Your Git logins")
        case "pay": String(localized: "Payouts from your wallet")
        case "invites": String(localized: "Invites paid from your wallet")
        case "sphinx": String(localized: "Messages as Support")
        case "binaries", "runtimes": String(localized: "Other programs")
        case "images": String(localized: "Containers")
        default: name
        }
    }
}
