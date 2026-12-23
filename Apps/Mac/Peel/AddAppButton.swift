import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import UniformTypeIdentifiers

/// Add app…: picks an app's file, then shows what is in it to add or leave
/// (`AppModel+AddApp`). In All apps, and in Private server for its app.
struct AddAppButton: View {
    @Environment(AppModel.self) private var model
    let place: AddAppState.Place
    var title = String(localized: "Add app…")
    var small = false

    var body: some View {
        let adding = model.addingApp
        let here = adding.place == place
        Button(action: choose) { Text(title).buttonProgress(here && adding.working && adding.app == nil) }
            .buttonStyle(.peel(.outline, size: small ? .sm : .md))
            .disabled(!model.takesApps || adding.working)
            .peelPopover(isPresented: Binding(get: { here && (adding.app != nil || adding.problem != nil) },
                                              set: { if !$0, !adding.working { adding.close() } }), edge: .trailing) {
                AddAppPanel()
            }
    }

    private func choose() {
        guard let file = FilePanels().open(prompt: String(localized: "Open"), multiple: false, types: [.zip])?.first else { return }
        Task { await model.readApp(file, from: place) }
    }
}

/// What is in the file: who it says made it, its fingerprint, what it can
/// use and what it replaces. Then Add.
struct AddAppPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let adding = model.addingApp
        Panel(adding.app.map { $0.installed == nil || $0.isHere ? String(localized: "Add \($0.name)?") : String(localized: "Replace \($0.name)?") } ?? String(localized: "Add app"), close: adding.close) {
            if let app = adding.app {
                VStack(alignment: .leading, spacing: 12) {
                    // For a server set up from here, with what it would install there.
                    let news = model.server.owner?.hasNews(app, adding.sets) == true ? adding.sets : nil
                    AppFacts(app: app, downloads: news?.address)
                    if let _ = news {
                        Text("It installs a program on your server and an app on this Mac. Go on only if you trust who gave it to you.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if app.isHere {
                        Text("You already have this version.")
                    } else {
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
                Button(adding.app.map { !$0.isHere } == true ? String(localized: "Cancel") : String(localized: "Close"), action: adding.close).buttonStyle(.peel(.outline, size: .sm)).disabled(adding.working)
                if let app = adding.app, !app.isHere {
                    Button { Task { await model.addApp() } } label: {
                        Text(app.installed == nil ? String(localized: "Add") : String(localized: "Replace")).buttonProgress(adding.working)
                    }
                    .buttonStyle(.peel(.primary, size: .sm))
                    .disabled(adding.working)
                }
            }
        }
    }
}

/// What an app's file says of itself: who it says made it, what it can use,
/// where its server program comes from, and its fingerprint.
struct AppFacts: View {
    let app: AppPackage
    var downloads: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let about = app.about { Text(verbatim: about).fixedSize(horizontal: false, vertical: true) }
            line(String(localized: "Version"), app.version)
            line(String(localized: "Made by"), String(localized: "\(app.maker), says the file. Peel can't check."))
            line(String(localized: "Contains"), contents(app))
            if !uses(app).isEmpty { line(String(localized: "Can use"), uses(app)) }
            if let downloads { line(String(localized: "Downloads from"), downloads) }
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
                Text("Compare it with the one its maker gives you.").muted()
            }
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
