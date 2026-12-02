import Foundation

/// The services the agent answers with, on a pasted API key that strut is
/// given (`AutomationsClient.setModel`).
public enum AgentProvider: String, Codable, CaseIterable, Sendable, Hashable {
    case anthropic
    case openAI = "openai"
    case openRouter = "openrouter"
    case google
    /// Any OpenAI-compatible endpoint (Mistral, DeepSeek, Groq, Together,
    /// Fireworks, xAI, Azure, Ollama, ...): the person gives its base URL,
    /// a key and a model id. See `customPresets`.
    case custom

    /// A model the provider offers, as the picker shows it.
    public struct Model: Sendable, Hashable {
        public let id: String
        public let name: String
    }

    public var name: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .openRouter: "OpenRouter"
        case .google: "Google"
        case .custom: String(localized: "Custom", table: "Shared")
        }
    }

    /// One line under the name in the provider list.
    public var detail: String {
        switch self {
        case .anthropic: String(localized: "Claude models · API key", table: "Shared")
        case .openAI: String(localized: "GPT models · API key", table: "Shared")
        case .openRouter: String(localized: "Many providers, one account · API key", table: "Shared")
        case .google: String(localized: "Gemini models · API key", table: "Shared")
        case .custom: String(localized: "Any OpenAI-compatible endpoint · URL and API key", table: "Shared")
        }
    }

    /// Where a person makes a key.
    public var keyPage: URL? {
        switch self {
        case .anthropic: URL(string: "https://console.anthropic.com/settings/keys")!
        case .openAI: URL(string: "https://platform.openai.com/api-keys")!
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")!
        case .google: URL(string: "https://aistudio.google.com/apikey")!
        case .custom: nil
        }
    }

    /// The picker's models, the recommended one first.
    public var models: [Model] {
        switch self {
        case .anthropic:
            [Model(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"),
             Model(id: "claude-opus-5-5", name: "Claude Opus 5.5"),
             Model(id: "claude-haiku-5-5", name: "Claude Haiku 5.5")]
        case .openAI:
            [Model(id: "gpt-5", name: "GPT-5"), Model(id: "gpt-5-mini", name: "GPT-5 mini")]
        case .openRouter:
            [Model(id: "anthropic/claude-sonnet-5.5", name: "Claude Sonnet 5.5"),
             Model(id: "openai/gpt-5", name: "GPT-5")]
        case .google:
            [Model(id: "gemini-4-argon", name: "Gemini 4 Argon"),
             Model(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen")]
        case .custom:
            []
        }
    }

    public var recommendedModel: String { models.first?.id ?? "" }

    /// Starting points for `.custom`: the endpoint and a model to try. Azure's
    /// URL is per resource (and its model a deployment name), so it is a template.
    public static let customPresets: [CustomPreset] = [
        CustomPreset(name: "xAI", baseURL: "https://api.x.ai/v1", model: "grok-4"),
        CustomPreset(name: "Mistral", baseURL: "https://api.mistral.ai/v1", model: "mistral-large-latest"),
        CustomPreset(name: "DeepSeek", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
        CustomPreset(name: "Groq", baseURL: "https://api.groq.com/openai/v1", model: "llama-3.3-70b-versatile"),
        CustomPreset(name: "Together", baseURL: "https://api.together.xyz/v1", model: "meta-llama/Llama-3.3-70B-Instruct-Turbo"),
        CustomPreset(name: "Fireworks", baseURL: "https://api.fireworks.ai/inference/v1", model: "accounts/fireworks/models/llama-v3p3-70b-instruct"),
        CustomPreset(name: "Azure OpenAI", baseURL: "https://YOUR-RESOURCE.openai.azure.com/openai/v1", model: ""),
        CustomPreset(name: "Ollama (local)", baseURL: "http://localhost:11434/v1", model: ""),
        CustomPreset(name: "Other", baseURL: "", model: ""),
    ]

    public struct CustomPreset: Sendable, Hashable {
        public let name: String
        public let baseURL: String
        public let model: String
    }

    /// A model's name as the picker shows it; an id it does not list as itself.
    public func modelName(_ id: String) -> String {
        models.first { $0.id == id }?.name ?? id
    }
}

/// A connected model: the provider, the model and the key. Kept whole in
/// the device's Keychain (`AgentCredentialStore`), never in the agent's
/// store; it prints without the key.
public struct AgentCredential: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var provider: AgentProvider
    public var model: String
    public var apiKey: String
    /// The endpoint of a `.custom` provider; nil for the others.
    public var baseURL: String?
    /// The agent's name from the preferences file (`ai_agent_config`),
    /// kept beside the key so it goes back unchanged; nil when none came.
    /// Stored credentials from before it was kept decode with none.
    public var agentName: String?

    public init(provider: AgentProvider, model: String, apiKey: String, agentName: String? = nil, baseURL: String? = nil) {
        self.provider = provider
        self.model = model
        self.apiKey = apiKey
        self.agentName = agentName
        self.baseURL = baseURL
    }

    /// The key's last four characters, all a screen shows of it.
    public var keyHint: String { String(apiKey.suffix(4)) }

    public var description: String { "AgentCredential(\(provider.rawValue), \(model), [key])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["provider": provider, "model": model]) }
}

/// Where the connected model's credential is kept: this device's Keychain
/// in the app.
public protocol AgentCredentialStore: Sendable {
    func read() throws -> AgentCredential?
    func write(_ credential: AgentCredential) throws
    func delete() throws
}
