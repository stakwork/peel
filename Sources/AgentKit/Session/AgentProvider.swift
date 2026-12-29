import Foundation

/// A model service the agent can answer with: DATA, not code. The four
/// built-ins (`defaults`) are strut's own providers: the person gives each a
/// key and models, or deletes it, but its name, style and endpoint are fixed
/// (`fixed`). Any other OpenAI-, Anthropic-, Google- or OpenRouter-compatible
/// service, another endpoint for one of those APIs included, is added as a
/// provider of its own (name, base URL, API style, key, extra headers). strut
/// is handed the built-ins' keys and the added records
/// (`AutomationsClient.setModel`) and calls the model as `<id>/<model>`.
public struct AgentProvider: Codable, Sendable, Hashable, Identifiable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    /// The wire protocol a service speaks. The raw value is strut's `apiStyle`.
    public enum Style: String, Codable, CaseIterable, Sendable, Hashable {
        case openai, anthropic, google, openrouter

        public var name: String {
            switch self {
            case .openai: String(localized: "OpenAI-compatible", table: "Shared")
            case .anthropic: String(localized: "Anthropic", table: "Shared")
            case .google: String(localized: "Google Gemini", table: "Shared")
            case .openrouter: String(localized: "OpenRouter", table: "Shared")
            }
        }

        /// Where the style's own service lives: used when a record names no base URL.
        public var defaultBaseURL: String {
            switch self {
            case .openai: "https://api.openai.com/v1"
            case .anthropic: "https://api.anthropic.com/v1"
            case .google: "https://generativelanguage.googleapis.com/v1beta"
            case .openrouter: "https://openrouter.ai/api/v1"
            }
        }
    }

    /// A model the provider offers, as the picker shows it.
    public struct Model: Sendable, Hashable {
        public let id: String
        public let name: String
    }

    /// The name strut calls it by (`<id>/<model>`): lower case letters, digits, `-`, `_`.
    public var id: String
    public var name: String
    public var style: Style
    /// The endpoint, version path included; nil is the style's own.
    public var baseURL: String?
    /// The key. Empty for a local service that takes none (Ollama).
    public var apiKey: String
    /// Extra request headers (an Azure `api-key`, an organization id).
    public var headers: [String: String]
    /// The models the person typed or fetched from the service's `/models`.
    /// Empty: the bundled fallback for a built-in, else none.
    public var modelIDs: [String]
    /// Where a person makes a key, when known.
    public var keyPage: URL?

    public init(
        id: String, name: String, style: Style, baseURL: String? = nil, apiKey: String = "", headers: [String: String] = [:],
        modelIDs: [String] = [], keyPage: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.style = style
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.headers = headers
        self.modelIDs = modelIDs
        self.keyPage = keyPage
    }

    // MARK: The default records

    public static let anthropic = AgentProvider(
        id: "anthropic", name: "Anthropic", style: .anthropic, keyPage: URL(string: "https://console.anthropic.com/settings/keys"))
    public static let openAI = AgentProvider(
        id: "openai", name: "OpenAI", style: .openai,
        keyPage: URL(string: "https://platform.openai.com/api-keys"))
    public static let google = AgentProvider(
        id: "google", name: "Google", style: .google, keyPage: URL(string: "https://aistudio.google.com/apikey"))
    public static let openRouter = AgentProvider(
        id: "openrouter", name: "OpenRouter", style: .openrouter, keyPage: URL(string: "https://openrouter.ai/settings/keys"))

    /// What a person starts with, and gets back from "Restore defaults".
    public static let defaults: [AgentProvider] = [.anthropic, .openAI, .google, .openRouter]

    /// A small bundled list for a default record that has no models of its own
    /// yet: a starting point, never the source of truth (fetch the real list).
    private static let bundledModels: [String: [Model]] = [
        "anthropic": [Model(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"), Model(id: "claude-opus-5-5", name: "Claude Opus 5.5")],
        "openai": [Model(id: "gpt-5", name: "GPT-5"), Model(id: "gpt-5-mini", name: "GPT-5 mini")],
        "google": [
            Model(id: "gemini-4-argon", name: "Gemini 4 Argon"),
            Model(id: "gemini-4-carbon", name: "Gemini 4 Carbon"),
            Model(id: "gemini-4-neon", name: "Gemini 4 Neon"),
            Model(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen"),
        ],
        "openrouter": [Model(id: "anthropic/claude-sonnet-5.5", name: "Claude Sonnet 5.5"), Model(id: "openai/gpt-5", name: "GPT-5")],
    ]

    // MARK: Reading it

    /// The picker's models: the person's or fetched ones, else the bundled fallback.
    public var models: [Model] {
        let bundled = Self.bundledModels[id] ?? []
        guard !modelIDs.isEmpty else { return bundled }
        return modelIDs.map { model in Model(id: model, name: bundled.first { $0.id == model }?.name ?? model) }
    }

    public var recommendedModel: String { models.first?.id ?? "" }

    /// A model's name as the picker shows it; an id it does not list as itself.
    public func modelName(_ id: String) -> String {
        models.first { $0.id == id }?.name ?? id
    }

    /// One of the four built-ins: only its key and models are the person's.
    public var isBuiltIn: Bool { Self.defaults.contains { $0.id == id } }

    /// A built-in with its own name, style and endpoint (its key and models
    /// kept), as one edited before they were fixed reads now; any other
    /// provider as it is. strut refuses a record that would replace one of
    /// its own providers, so a built-in never carries an endpoint of its own.
    public var fixed: AgentProvider {
        guard var builtIn = Self.defaults.first(where: { $0.id == id }) else { return self }
        builtIn.apiKey = apiKey
        builtIn.modelIDs = modelIDs
        return builtIn
    }

    /// The same record without its key: what a screen may hold.
    public var withoutKey: AgentProvider {
        var copy = self
        copy.apiKey = ""
        return copy
    }

    /// A new id from `name`, free among `taken`: "My Proxy" is `my-proxy`.
    public static func id(for name: String, avoiding taken: Set<String>) -> String {
        var slug = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = slug.isEmpty ? "provider" : slug
        var candidate = base
        var n = 2
        while taken.contains(candidate) { candidate = "\(base)-\(n)"; n += 1 }
        return candidate
    }

    public var description: String { "AgentProvider(\(id), \(style.rawValue), [key])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["id": id, "style": style]) }
}

/// A connected model: the provider, the model and the key. Kept whole in
/// the device's Keychain (`AgentCredentialStore`), never in the agent's
/// store; it prints without the key. It also keeps the person's whole list of
/// providers (`providers`, their keys too), so what they edited and added is
/// there next time.
public struct AgentCredential: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    /// The connected provider, key included.
    public var provider: AgentProvider
    public var model: String
    /// Every provider the person has, the connected one among them.
    public var providers: [AgentProvider]
    /// The agent's name from the preferences file (`ai_agent_config`),
    /// kept beside the key so it goes back unchanged; nil when none came.
    /// Stored credentials from before it was kept decode with none.
    public var agentName: String?

    public init(provider: AgentProvider, model: String, providers: [AgentProvider]? = nil, agentName: String? = nil) {
        let provider = provider.fixed
        self.provider = provider
        self.model = model
        var list = (providers ?? AgentProvider.defaults).map(\.fixed)
        if let at = list.firstIndex(where: { $0.id == provider.id }) { list[at] = provider } else { list.append(provider) }
        self.providers = list
        self.agentName = agentName
    }

    /// A built-in provider with `apiKey`.
    public init(provider: AgentProvider, model: String, apiKey: String, agentName: String? = nil) {
        var keyed = provider
        keyed.apiKey = apiKey
        self.init(provider: keyed, model: model, agentName: agentName)
    }

    public var apiKey: String { provider.apiKey }

    /// The key's last four characters, all a screen shows of it.
    public var keyHint: String { String(apiKey.suffix(4)) }

    public var description: String { "AgentCredential(\(provider.id), \(model), [key])" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["provider": provider.id, "model": model]) }

    // Stored before providers were data: `{provider: "anthropic", model, apiKey, agentName}`.
    private enum CodingKeys: String, CodingKey { case provider, model, providers, agentName, apiKey }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decode(String.self, forKey: .model)
        agentName = try c.decodeIfPresent(String.self, forKey: .agentName)
        if let current = try? c.decode(AgentProvider.self, forKey: .provider) {
            provider = current.fixed
            providers = (try c.decodeIfPresent([AgentProvider].self, forKey: .providers) ?? AgentProvider.defaults).map(\.fixed)
        } else {
            let legacyID = try c.decode(String.self, forKey: .provider)
            var legacy = AgentProvider.defaults.first { $0.id == legacyID } ?? .anthropic
            legacy.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
            provider = legacy
            providers = AgentProvider.defaults.map { $0.id == legacy.id ? legacy : $0 }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(provider, forKey: .provider)
        try c.encode(model, forKey: .model)
        try c.encode(providers, forKey: .providers)
        try c.encodeIfPresent(agentName, forKey: .agentName)
    }
}

/// Where the connected model's credential is kept: this device's Keychain
/// in the app.
public protocol AgentCredentialStore: Sendable {
    func read() throws -> AgentCredential?
    func write(_ credential: AgentCredential) throws
    func delete() throws
}

/// A provider's models, from the service itself: `GET <base>/models`, as each
/// API style answers it. Nothing is hardcoded about what a service offers.
public enum ProviderModels {
    public enum Failure: Error, LocalizedError {
        case refused(Int)
        case unreadable

        public var errorDescription: String? {
            switch self {
            case .refused(let status): String(localized: "The service answered HTTP \(status).", table: "Shared")
            case .unreadable: String(localized: "The service's model list could not be read.", table: "Shared")
            }
        }
    }

    /// The request for `provider`'s model list. Its key goes in a header, never
    /// in the address, which logs and error messages keep.
    public static func request(for provider: AgentProvider) -> URLRequest? {
        let base = (provider.baseURL?.isEmpty == false ? provider.baseURL! : provider.style.defaultBaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: base + "/models") else { return nil }
        var headers: [String: String] = [:]
        let key = provider.apiKey.isEmpty ? nil : provider.apiKey
        switch provider.style {
        case .anthropic:
            headers["x-api-key"] = key
            headers["anthropic-version"] = "2023-06-01"
        case .google:
            headers["x-goog-api-key"] = key
            components.queryItems = [URLQueryItem(name: "pageSize", value: "200")]
        case .openai, .openrouter:
            headers["Authorization"] = key.map { "Bearer \($0)" }
        }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        // Then the person's own, which win, as in strut, however their names are cased.
        for (name, value) in provider.headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    /// The model ids in an answer, sorted. Google lists `models/<id>`, and
    /// only those that can generate text; the others, `data[].id`.
    public static func parse(_ data: Data, style: AgentProvider.Style) throws -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadable }
        let ids: [String]
        switch style {
        case .google:
            let models = json["models"] as? [[String: Any]] ?? []
            ids = models.compactMap { model in
                guard let name = model["name"] as? String else { return nil }
                if let methods = model["supportedGenerationMethods"] as? [String], !methods.contains("generateContent") { return nil }
                return name.hasPrefix("models/") ? String(name.dropFirst("models/".count)) : name
            }
        default:
            guard let list = json["data"] as? [[String: Any]] else { throw Failure.unreadable }
            ids = list.compactMap { $0["id"] as? String }
        }
        return Array(Set(ids)).sorted()
    }

    /// No cache and no cookies: a request carries the person's key, which
    /// belongs in the Keychain alone. And no redirects, which would take the
    /// key's header to whatever host they name.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// Asks the service. Throws when it refuses (a wrong key, a service with no list).
    public static func fetch(for provider: AgentProvider) async throws -> [String] {
        guard let request = request(for: provider) else { throw Failure.unreadable }
        let (data, response) = try await session.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) { throw Failure.refused(status) }
        return try parse(data, style: provider.style)
    }
}
