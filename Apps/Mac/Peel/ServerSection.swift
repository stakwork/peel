import PeelAgent
import PeelCore
import PeelUI
import SwiftUI
import UniformTypeIdentifiers

/// Account › Connections › Your server (`AppModel+Server`): added with this
/// Mac's key and the code the server gives for it; then whether it answers,
/// its app (added from a file, opened from here) and Remove.
struct ServerSection: View {
    @Environment(AppModel.self) private var model
    @State private var removing = false

    var body: some View {
        let server = model.server
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(String(localized: "Your server")) {
                if let code = server.code {
                    row(code)
                } else if server.adding {
                    AddServerForm()
                } else {
                    Fact(String(localized: "Your server")) {
                        Text("Use an app that runs on a server of yours.").muted()
                    } trailing: {
                        Button("Add server") { server.adding = true }
                            .buttonStyle(.peel(.outline))
                            .disabled(model.memoryServer == nil)
                    }
                }
            }
            if let problem = server.problem {
                Text(problem)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .task(id: server.app) { if server.app != nil { model.refreshApps(force: true) } }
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
                    Button(action: chooseApp) {
                        Text(model.server.app == nil ? String(localized: "Add app…") : String(localized: "Update app…"))
                            .buttonProgress(model.server.installing)
                    }
                    .buttonStyle(.peel(.outline))
                    .disabled(model.server.installing || model.memoryServer == nil)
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

    private func chooseApp() {
        guard let file = FilePanels().open(prompt: String(localized: "Add"), multiple: false, types: [.zip])?.first else { return }
        Task { await model.installServerApp(file) }
    }
}

/// This Mac's key, for the server, and the code it gives back.
private struct AddServerForm: View {
    @Environment(AppModel.self) private var model
    @State private var code = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormLabel("Add a server", detail: "Give your server this Mac's key. It gives you a code.")
            FormItem(label: "This Mac's key") {
                HStack(spacing: Theme.Space.sm) {
                    Text(verbatim: model.server.publicKey ?? "")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let key = model.server.publicKey { CopyButton(String(localized: "Copy key"), text: key) }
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

    private func add() { problem = model.addServer(code) }
}
