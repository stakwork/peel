import AgentKit
import SwiftUI
import PeelCore
import PeelUI

/// Connect a model: the provider, its API key (pasted, or typed) and the
/// model, kept in this Mac's Keychain and handed to strut, which the agent
/// answers with (`AppModel.modelChanged`). A key that could not be kept
/// says so under it. Opens beside the button that opened it.
struct AgentConnectPanel: View {
    @Environment(AppModel.self) private var model
    let agent: AgentSession
    let done: () -> Void

    @State private var provider: AgentProvider
    @State private var modelID: String
    @State private var key = ""
    @State private var baseURL: String
    @State private var preset = AgentProvider.customPresets[0]
    @State private var problem: String?

    init(agent: AgentSession, done: @escaping () -> Void) {
        self.agent = agent
        self.done = done
        let provider = agent.connection?.provider ?? .anthropic
        _provider = State(initialValue: provider)
        _modelID = State(initialValue: agent.connection?.model ?? provider.recommendedModel)
        _baseURL = State(initialValue: agent.connection?.baseURL ?? "")
    }

    var body: some View {
        Panel(String(localized: "Connect a model"), close: done) {
            VStack(alignment: .leading, spacing: 16) {
                FormItem(label: String(localized: "Provider")) {
                    PeelDropdown(
                        selection: provider,
                        options: AgentProvider.allCases.map { ($0, "\($0.name) · \($0.detail)") }
                    ) { chosen in
                        guard chosen != provider else { return }
                        provider = chosen
                        modelID = chosen.recommendedModel
                        problem = nil
                    }
                }
                if provider == .custom {
                    FormItem(label: String(localized: "Service")) {
                        PeelDropdown(selection: preset, options: AgentProvider.customPresets.map { ($0, $0.name) }) { chosen in
                            preset = chosen
                            baseURL = chosen.baseURL
                            modelID = chosen.model
                        }
                    }
                    FormItem(label: String(localized: "Base URL")) {
                        FormTextField(label: String(localized: "Base URL"), text: $baseURL, problem: false)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    FormItem(label: String(localized: "\(provider.name) API key"), problem: problem) {
                        HStack(spacing: 8) {
                            FormTextField(label: String(localized: "\(provider.name) API key"), text: $key, problem: problem != nil,
                                          focusOnAppear: true, secure: true)
                                .onSubmit { connect() }
                            Button("Paste") {
                                if let pasted = Clipboard.paste() { key = pasted.trimmed }
                            }
                            .buttonStyle(.peel(.outline))
                        }
                    }
                    if let page = provider.keyPage {
                        Button("Get a key from \(provider.name)") {
                            model.web.open(page)
                        }
                        .buttonStyle(.peel(.link, size: .sm))
                    }
                }
                if model.agentKeyAvailable {
                    // The preferences file holds a different key from your
                    // other device; never taken over this one unasked.
                    VStack(alignment: .leading, spacing: 4) {
                        Text("A different agent key from your other device is available.")
                        Button("Use that key instead") { adopt() }
                            .buttonStyle(.peel(.link, size: .sm))
                    }
                }
                FormItem(label: String(localized: "Model")) {
                    if provider == .custom {
                        FormTextField(label: String(localized: "Model"), text: $modelID, problem: false)
                    } else {
                    PeelDropdown(
                        selection: modelID,
                        options: provider.models.map { model in
                            (model.id, model.id == provider.recommendedModel ? "\(model.name) (recommended)" : model.name)
                        }
                    ) { modelID = $0 }
                    }
                }
            }
            .padding(.top, 10)
        } footer: {
            FormFooter(problem: nil) {
                Button("Cancel", action: done)
                    .buttonStyle(.peel(.outline))
                Button("Connect") { connect() }
                    .buttonStyle(.peel(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(key.trimmed.isEmpty || (provider == .custom && (baseURL.trimmed.isEmpty || modelID.trimmed.isEmpty)))
            }
        }
    }

    private func connect() {
        let key = key.trimmed
        guard !key.isEmpty else { return }
        do {
            try agent.connect(AgentCredential(
                provider: provider, model: modelID.trimmed, apiKey: key,
                baseURL: provider == .custom ? baseURL.trimmed : nil))
            // Chosen here, so it follows the account: dated and synced shortly.
            Task { try? await model.engine?.agentCredentialConnected() }
            done()
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "keep the key"))
        }
    }

    /// The key the file holds, after the person asked for it: kept in the
    /// Keychain and handed to strut as a manual connect would be.
    private func adopt() {
        Task {
            do {
                try await model.adoptSyncedAgentKey()
                done()
            } catch {
                problem = PeelError.problem(error, couldNot: String(localized: "take the key from your other device"))
            }
        }
    }
}
