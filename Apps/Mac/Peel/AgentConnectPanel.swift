import AgentKit
import SwiftUI
import PeelCore
import PeelUI

/// Connect a model. Providers are the person's own list: the four built-ins,
/// which take only a key, and any they add (name, API style, base URL, key,
/// extra headers). The model is typed, or fetched from the service's
/// own `/models`. All of it is kept in this Mac's Keychain and handed to
/// strut, which the agent answers with (`AppModel.modelChanged`). A key that
/// could not be kept says so under it. Opens beside the button that opened it.
struct AgentConnectPanel: View {
    @Environment(AppModel.self) private var model
    let agent: AgentSession
    let done: () -> Void

    @State private var providers: [AgentProvider]
    @State private var selectedID: String
    @State private var modelID: String
    /// The headers as typed, one `Name: value` a line.
    @State private var headerText: String
    @State private var problem: String?
    @State private var connecting = false
    @State private var canSaveAnyway = false
    @State private var fetching = false
    @State private var fetchProblem: String?

    init(agent: AgentSession, done: @escaping () -> Void) {
        self.agent = agent
        self.done = done
        let list = agent.providerList()
        let current = agent.connection?.provider.id
        let selected = list.first { $0.id == current } ?? list.first ?? .anthropic
        _providers = State(initialValue: list)
        _selectedID = State(initialValue: selected.id)
        _modelID = State(initialValue: agent.connection?.model ?? selected.recommendedModel)
        _headerText = State(initialValue: Self.text(of: selected.headers))
    }

    private var selected: AgentProvider? { providers.first { $0.id == selectedID } }

    /// A binding to one field of the selected provider.
    private func field<T>(_ path: WritableKeyPath<AgentProvider, T>, default empty: T) -> Binding<T> {
        Binding(
            get: { selected?[keyPath: path] ?? empty },
            set: { value in
                guard let at = providers.firstIndex(where: { $0.id == selectedID }) else { return }
                providers[at][keyPath: path] = value
                canSaveAnyway = false
            })
    }

    private var baseURLText: Binding<String> {
        Binding(get: { selected?.baseURL ?? "" }, set: { value in
            guard let at = providers.firstIndex(where: { $0.id == selectedID }) else { return }
            providers[at].baseURL = value.isEmpty ? nil : value
            canSaveAnyway = false
        })
    }

    var body: some View {
        Panel(String(localized: "Connect a model"), close: done) {
            VStack(alignment: .leading, spacing: 16) {
                FormItem(label: String(localized: "Provider")) {
                    HStack(spacing: 8) {
                        PeelDropdown(selection: selectedID, options: providers.map { ($0.id, $0.name) }) { choose($0) }
                        Button("Add") { add() }.buttonStyle(.peel(.outline))
                        Button("Remove") { remove() }.buttonStyle(.peel(.outline)).disabled(providers.count < 2)
                    }
                }
                if let selected {
                    // A built-in is strut's own provider: only its key is the person's.
                    if !selected.isBuiltIn {
                        FormItem(label: String(localized: "Name")) {
                            FormTextField(label: String(localized: "Name"), text: field(\.name, default: ""))
                        }
                        FormItem(label: String(localized: "API style")) {
                            PeelDropdown(
                                selection: selected.style,
                                options: AgentProvider.Style.allCases.map { ($0, $0.name) }
                            ) { field(\.style, default: .openai).wrappedValue = $0 }
                        }
                        FormItem(label: String(localized: "Base URL")) {
                            FormTextField(label: String(localized: "Base URL"), prompt: selected.style.defaultBaseURL,
                                          text: baseURLText)
                        }
                    }
                    FormItem(label: String(localized: "API key"), problem: problem) {
                        HStack(spacing: 8) {
                            FormTextField(label: String(localized: "API key"), text: field(\.apiKey, default: ""),
                                          problem: problem != nil, focusOnAppear: true, secure: true)
                                .onSubmit { connect() }
                            Button("Paste") {
                                if let pasted = Clipboard.paste() { field(\.apiKey, default: "").wrappedValue = pasted.trimmed }
                            }
                            .buttonStyle(.peel(.outline))
                        }
                    }
                    if let page = selected.keyPage {
                        Button("Get a key from \(selected.name)") { model.web.open(page) }
                            .buttonStyle(.peel(.link, size: .sm))
                    }
                    if !selected.isBuiltIn {
                        FormItem(label: String(localized: "Extra headers (one “Name: value” per line)")) {
                            FormTextField(label: String(localized: "Extra headers"), text: $headerText, axis: .vertical, monospaced: true)
                                .onChange(of: headerText) { _, text in
                                    field(\.headers, default: [:]).wrappedValue = Self.headers(from: text)
                                }
                        }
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
                FormItem(label: String(localized: "Model"), problem: fetchProblem) {
                    VStack(alignment: .leading, spacing: 8) {
                        FormTextField(label: String(localized: "Model"), text: $modelID, problem: fetchProblem != nil)
                        HStack(spacing: 8) {
                            Button(fetching ? "Fetching…" : "Fetch models") { fetchModels() }
                                .buttonStyle(.peel(.outline)).disabled(fetching)
                            if let choices = selected?.models, !choices.isEmpty {
                                PeelDropdown(selection: modelID, options: choices.map { ($0.id, $0.name) }) { modelID = $0 }
                            }
                        }
                    }
                }
                Button("Restore built-in providers") { restoreDefaults() }
                    .buttonStyle(.peel(.link, size: .sm))
            }
            .padding(.top, 10)
        } footer: {
            FormFooter(problem: nil) {
                Button("Cancel", action: done)
                    .buttonStyle(.peel(.outline))
                if canSaveAnyway, let selected, !selected.isBuiltIn {
                    Button("Save anyway") { saveCurrent() }
                        .buttonStyle(.peel(.outline))
                        .disabled(!canConnect || connecting)
                }
                Button(connecting ? "Connecting…" : "Connect") { connect() }
                    .buttonStyle(.peel(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConnect || connecting)
            }
        }
    }

    /// A key, or a URL of its own (a local service takes no key), and a model.
    private var canConnect: Bool {
        guard let selected else { return false }
        return (!selected.apiKey.trimmed.isEmpty || !(selected.baseURL ?? "").trimmed.isEmpty) && !modelID.trimmed.isEmpty
    }

    private func choose(_ id: String) {
        guard id != selectedID, let next = providers.first(where: { $0.id == id }) else { return }
        selectedID = id
        modelID = next.recommendedModel
        headerText = Self.text(of: next.headers)
        problem = nil
        canSaveAnyway = false
        fetchProblem = nil
    }

    private func add() {
        let id = AgentProvider.id(for: "provider", avoiding: Set(providers.map(\.id)))
        providers.append(AgentProvider(id: id, name: String(localized: "New provider"), style: .openai))
        choose(id)
    }

    private func remove() {
        providers.removeAll { $0.id == selectedID }
        if let first = providers.first { choose(first.id) }
    }

    private func restoreDefaults() {
        for builtIn in AgentProvider.defaults where !providers.contains(where: { $0.id == builtIn.id }) { providers.append(builtIn) }
    }

    private func fetchModels() {
        guard let provider = selected else { return }
        fetching = true
        fetchProblem = nil
        Task {
            defer { fetching = false }
            do {
                let ids = try await ProviderModels.fetch(for: provider)
                guard let at = providers.firstIndex(where: { $0.id == provider.id }) else { return }
                providers[at].modelIDs = ids
                if !ids.contains(modelID), let first = ids.first { modelID = first }
            } catch {
                fetchProblem = PeelError.problem(error, couldNot: String(localized: "fetch the model list"))
            }
        }
    }

    private func connect() {
        guard var provider = selected, canConnect, !connecting else { return }
        provider.apiKey = provider.apiKey.trimmed
        if let at = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[at].apiKey = provider.apiKey
        }
        connecting = true
        problem = nil
        canSaveAnyway = false
        Task {
            defer { connecting = false }
            do {
                _ = try await ProviderModels.fetch(for: provider)
                guard selectedID == provider.id else { return }
                save(provider)
            } catch ProviderModels.Failure.refused(let status) where status == 401 || status == 403 {
                guard selectedID == provider.id else { return }
                problem = String(localized: "\(provider.name) rejected this API key (HTTP \(status)). Check your key and try again.")
            } catch {
                guard selectedID == provider.id else { return }
                let reason = PeelError.problem(error, couldNot: String(localized: "verify the API key"))
                if !provider.isBuiltIn {
                    problem = reason + " " + String(localized: "If this custom provider does not support /models, you can save anyway.")
                    canSaveAnyway = true
                } else {
                    problem = reason
                }
            }
        }
    }

    private func saveCurrent() {
        guard var provider = selected, canConnect, !connecting, !provider.isBuiltIn else { return }
        provider.apiKey = provider.apiKey.trimmed
        if let at = providers.firstIndex(where: { $0.id == provider.id }) {
            providers[at].apiKey = provider.apiKey
        }
        save(provider)
    }

    private func save(_ provider: AgentProvider) {
        do {
            // A name the person changed keeps its id: strut and the model's name use it.
            try agent.connect(AgentCredential(provider: provider, model: modelID.trimmed, providers: providers))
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

    static func text(of headers: [String: String]) -> String {
        headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }

    static func headers(from text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { out[name] = value }
        }
        return out
    }
}
