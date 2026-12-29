import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import UniformTypeIdentifiers

/// Account › Connections › Private server (`AppModel+Server`): each of the
/// person's servers, then the one row that adds another, with this Mac's key
/// and the code the server gives for it, or set up from here.
struct ServerSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let servers = model.servers
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(String(localized: "Private server")) {
                ForEach(servers.all) { ServerRows(server: $0) }
                if servers.adding {
                    AddServerForm(server: nil)
                } else if model.addingApp.place == .setUp {
                    ServerSetUpForm()
                } else if model.takesServer {
                    Fact(servers.all.isEmpty ? String(localized: "Private server") : String(localized: "Another server")) {
                        if servers.all.isEmpty { Text("For apps that need a server you run yourself.").muted() }
                    } trailing: {
                        HStack(spacing: Theme.Space.sm) {
                            Button("Set up a server", action: setUp)
                            Button("Connect private server") { servers.adding = true }
                        }
                        .buttonStyle(.peel(.outline))
                        .disabled(model.memoryServer == nil)
                    }
                }
            }
            if let problem = servers.problem { ServerProblemLine(problem).padding(.horizontal, 4) }
        }
        .onAppear { servers.all.forEach(model.readServerOwner) }
        .task(id: servers.all.map(\.app)) { if servers.all.contains(where: { $0.app != nil }) { model.refreshApps(force: true) } }
    }

    private func setUp() {
        guard let file = FilePanels().open(prompt: String(localized: "Open"), multiple: false, types: [.zip])?.first else { return }
        Task { await model.readApp(file, from: .setUp) }
    }
}

/// One server: whether it answers, what this Mac may approve there
/// (docs/strut-run.md), its app (added from a file, opened from here), New
/// code and Remove. For one set up from here, its people and Renew
/// (`ServerSetupViews`).
private struct ServerRows: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    @State private var removing = false
    @State private var moving = false

    var body: some View {
        if server.renewing {
            AddServerForm(server: server)
        } else if let owner = server.owner, let setup = owner.setup, setup.stage == .line {
            ServerLineForm(server: server, owner: owner, setup: setup)
        } else if let owner = server.owner, let setup = owner.setup, setup.stage == .approve {
            ServerApproveForm(server: server, owner: owner, setup: setup)
        } else {
            row
            if let owner = server.owner, let setup = owner.setup { ServerOwnerRows(server: server, owner: owner, setup: setup) }
        }
        if let problem = server.problem ?? (server.owner?.setup == nil ? server.owner?.problem : nil) {
            ServerProblemLine(problem).padding(settingsRowPadding)
        }
    }

    private var row: some View {
        Fact(server.name) {
            VStack(alignment: .leading, spacing: 2) {
                status
                if server.owner?.setup == nil, server.code != nil { permission }
                if let app = server.app {
                    Text(verbatim: Self.words(app)).muted()
                } else if let elsewhere = server.elsewhere {
                    if let name = elsewhere.name {
                        Text("Its app works with \(name) now.").muted()
                    } else {
                        Text(verbatim: Self.words(elsewhere.app)).muted()
                    }
                }
            }
        } trailing: {
            HStack(spacing: Theme.Space.sm) {
                if !removing {
                    if let page = model.appPage(of: server) {
                        Button("Open") { model.destination = .app(peer: nil, name: page.name) }
                            .buttonStyle(.peel(.outline))
                    } else if server.app == nil, server.elsewhere != nil {
                        Button { use() } label: { Text("Use here").buttonProgress(moving) }
                            .buttonStyle(.peel(.outline))
                            .disabled(moving)
                    }
                    if server.owner?.setup == nil {
                        Button("New code") { server.renewing = true }
                            .buttonStyle(.peel(.outline))
                    } else if [.refused, .silent].contains(server.status) {
                        Button("Show the line") { model.showServerLine(server) }.buttonStyle(.peel(.outline))
                    }
                    AddAppButton(place: .server(server.id), server: server)
                }
                InlineConfirm(trigger: String(localized: "Remove"), prompt: String(localized: "Remove \(server.name)?"),
                              explanation: ServerWords.removing(server.owner?.setup, listed: true),
                              confirm: String(localized: "Remove"), alignment: .trailing, confirming: $removing) {
                    await model.removeServer(server)
                }
            }
        }
    }

    private static func words(_ app: ServerApp) -> String {
        [app.package, app.version].compactMap { $0 }.joined(separator: " ")
    }

    private func use() {
        moving = true
        Task {
            await model.useApp(on: server)
            moving = false
        }
    }

    @ViewBuilder private var permission: some View {
        if let permission = server.run.store?.permission, permission.approves {
            let day = permission.expires.formatted(date: .abbreviated, time: .omitted)
            if permission.expires <= .now {
                Text("Your permission ran out \(day). Get a new code.").foregroundStyle(Theme.attention)
            } else if let names = permission.workflows {
                Text("Can approve until \(day): \(names.map(Self.title).formatted(.list(type: .and)))").muted()
            } else {
                Text("Can approve everything until \(day)").muted()
            }
        } else {
            Text("View only").muted()
        }
    }

    /// `create-invoice` as "Create invoice".
    private static func title(_ name: String) -> String {
        let words = name.replacing("-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    @ViewBuilder private var status: some View {
        switch server.status {
        case .connecting: Text("Connecting…").muted()
        case .connected: ConnectedLabel().fixedSize()
        case .refused: Text("It refused this Mac's code. Get a new one from the server.").foregroundStyle(Theme.attention)
        case .silent: Text("No answer. Trying again…").foregroundStyle(Theme.attention)
        }
    }
}

/// This Mac's key, for the server, and the code it gives back: one more
/// server's, or the next one of `server`.
private struct AddServerForm: View {
    @Environment(AppModel.self) private var model
    let server: ServerState?
    @State private var code = ""
    @State private var problem: String?
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        let key = model.servers.publicKey
        VStack(alignment: .leading, spacing: 14) {
            FormLabel(server == nil ? "Connect a private server" : "New code", detail: "Send this key to whoever set the server up. They send you a code.")
            FormItem(label: "This Mac's public key") {
                HStack(spacing: Theme.Space.sm) {
                    Text(verbatim: key ?? "")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let key { CopyButton(String(localized: "Copy public key"), text: key) }
                }
            }
            FormItem(label: "Code") {
                FormTextField(label: String(localized: "Code"), prompt: "srun1_…", text: $code, secure: true)
                    .onSubmit(add)
            }
            if naming { ServerNameField(name: $name, submit: add) }
            FormFooter(problem: problem) {
                Button("Cancel") { if let server { server.renewing = false } else { model.servers.adding = false } }
                    .buttonStyle(.peel(.outline))
                Button("Add", action: add)
                    .buttonStyle(.peel(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.trimmed.isEmpty || (naming && name.trimmed.isEmpty))
            }
        }
        .padding(settingsRowPadding)
        .onAppear { model.prepareServer() }
        .onChange(of: code) { (problem, naming) = (nil, false) }
    }

    private func add() {
        (problem, naming) = model.addServer(code, name: naming ? name : nil, for: server).asked
    }
}

/// Another server on this Mac has the name this one goes by.
struct ServerNameField: View {
    @Binding var name: String
    let submit: () -> Void

    var body: some View {
        FormItem(label: "Name", helper: "You already have a server with this name. Give this one another.") {
            FormTextField(label: String(localized: "Name"), text: $name, focusOnAppear: true).onSubmit(submit)
        }
    }
}
