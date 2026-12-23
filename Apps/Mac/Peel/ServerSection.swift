import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import UniformTypeIdentifiers

/// Account › Connections › Private server (`AppModel+Server`): added with this
/// Mac's key and the code the server gives for it; then whether it answers,
/// its app (added from a file, opened from here), New code while it does not
/// answer, and Remove. Or set up from here, with its people and Renew
/// (`ServerSetupViews`).
struct ServerSection: View {
    @Environment(AppModel.self) private var model
    @State private var removing = false

    var body: some View {
        let server = model.server
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(String(localized: "Private server")) {
                if server.adding {
                    AddServerForm()
                } else if model.addingApp.place == .setUp {
                    ServerSetUpForm()
                } else if let owner = server.owner, let setup = owner.setup, setup.stage == .line {
                    ServerLineForm(owner: owner, setup: setup)
                } else if let owner = server.owner, let setup = owner.setup, setup.stage == .approve {
                    ServerApproveForm(owner: owner, setup: setup)
                } else if let code = server.code {
                    row(code)
                    if let owner = server.owner, let setup = owner.setup { ServerOwnerRows(owner: owner, setup: setup) }
                } else {
                    Fact(String(localized: "Private server")) {
                        Text("For apps that need a server you run yourself.").muted()
                    } trailing: {
                        HStack(spacing: Theme.Space.sm) {
                            Button("Set up a server") { setUp() }
                            Button("Connect private server") { server.adding = true }
                        }
                        .buttonStyle(.peel(.outline))
                        .disabled(model.memoryServer == nil)
                    }
                }
            }
            if let problem = server.problem ?? (server.owner?.setup == nil ? server.owner?.problem : nil) {
                ServerProblemLine(problem).padding(.horizontal, 4)
            }
        }
        .onAppear { model.readServerOwner() }
        .task(id: server.app) { if server.app != nil { model.refreshApps(force: true) } }
    }

    private func setUp() {
        guard let file = FilePanels().open(prompt: String(localized: "Open"), multiple: false, types: [.zip])?.first else { return }
        Task { await model.readApp(file, from: .setUp) }
    }

    private func row(_ code: ServerCode) -> some View {
        Fact(code.server) {
            VStack(alignment: .leading, spacing: 2) {
                status
                if let app = model.server.app {
                    Text(verbatim: [app.package, app.version].compactMap { $0 }.joined(separator: " ")).muted()
                }
            }
        } trailing: {
            HStack(spacing: Theme.Space.sm) {
                if !removing {
                    if let page = model.serverAppPage {
                        Button("Open") { model.destination = .app(peer: nil, name: page.name) }
                            .buttonStyle(.peel(.outline))
                    }
                    if [.refused, .silent].contains(model.server.status) {
                        if model.server.owner?.setup == nil {
                            Button("New code") { model.server.adding = true }.buttonStyle(.peel(.outline))
                        } else {
                            Button("Show the line") { model.showServerLine() }.buttonStyle(.peel(.outline))
                        }
                    }
                    AddAppButton(place: .server, title: model.server.app == nil ? String(localized: "Add app…") : String(localized: "Update app…"))
                }
                InlineConfirm(trigger: String(localized: "Remove"), prompt: String(localized: "Remove \(code.server)?"),
                              explanation: String(localized: "This Mac can't reach it any more. Its app stays in Apps."),
                              confirm: String(localized: "Remove"), alignment: .trailing, confirming: $removing) {
                    await model.removeServer()
                }
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch model.server.status {
        case .connecting: Text("Connecting…").muted()
        case .connected: ConnectedLabel().fixedSize()
        case .refused: Text("It refused this Mac's code. Get a new one from the server.").foregroundStyle(Theme.attention)
        case .silent: Text("No answer. Trying again…").foregroundStyle(Theme.attention)
        }
    }
}

/// This Mac's key, for the server, and the code it gives back: the first one,
/// or a new one for the same key.
private struct AddServerForm: View {
    @Environment(AppModel.self) private var model
    @State private var code = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormLabel(model.server.code == nil ? "Connect a private server" : "New code", detail: "Send this key to whoever set the server up. They send you a code.")
            FormItem(label: "This Mac's key") {
                HStack(spacing: Theme.Space.sm) {
                    Text(verbatim: ask ?? "")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let ask { CopyButton(String(localized: "Copy key"), text: ask) }
                }
            }
            FormItem(label: "Code") {
                FormTextField(label: String(localized: "Code"), prompt: "srun1_…", text: $code, secure: true)
                    .onSubmit(add)
            }
            FormFooter(problem: problem) {
                Button("Cancel") { model.server.adding = false }
                    .buttonStyle(.peel(.outline))
                Button("Add", action: add)
                    .buttonStyle(.peel(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.trimmed.isEmpty)
            }
        }
        .padding(settingsRowPadding)
        .onAppear { model.prepareServer() }
        .onChange(of: code) { problem = nil }
    }

    /// This Mac's name and public key, as its owner's Peel takes them.
    private var ask: String? {
        model.server.publicKey.map { ServerPerson.ask(name: Host.current().localizedName ?? "Mac", key: $0) }
    }

    private func add() { problem = model.addServer(code) }
}
