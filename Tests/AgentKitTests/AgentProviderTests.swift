import Foundation
import Testing
@testable import AgentKit

/// Providers are the person's data: editable records, models from the
/// service itself, and a stored credential from before records still reads.
struct AgentProviderTests {
    @Test func aCredentialStoredBeforeProvidersWereDataStillReads() throws {
        let old = #"{"provider":"openai","model":"gpt-5","apiKey":"sk-old-9999","agentName":"Sphinx Agent"}"#
        let credential = try JSONDecoder().decode(AgentCredential.self, from: Data(old.utf8))
        #expect(credential.provider.id == "openai")
        #expect(credential.apiKey == "sk-old-9999")
        #expect(credential.agentName == "Sphinx Agent")
        #expect(credential.providers.map(\.id) == ["anthropic", "openai", "google", "openrouter"])
        #expect(credential.providers.first { $0.id == "openai" }?.apiKey == "sk-old-9999")
    }

    @Test func aCredentialRoundTripsWithItsEditedProviders() throws {
        var proxy = AgentProvider(id: "proxy", name: "Proxy", style: .openai, baseURL: "https://p/v1", apiKey: "k", headers: ["api-key": "k"])
        proxy.modelIDs = ["m1"]
        let credential = AgentCredential(provider: proxy, model: "m1", providers: AgentProvider.defaults)
        let back = try JSONDecoder().decode(AgentCredential.self, from: JSONEncoder().encode(credential))
        #expect(back == credential)
        #expect(back.providers.map(\.id) == ["anthropic", "openai", "google", "openrouter", "proxy"])
        #expect(!"\(credential)".contains("k]") && !"\(credential)".contains("api-key"))
    }

    @Test func ids() {
        #expect(AgentProvider.id(for: "My Proxy!", avoiding: []) == "my-proxy")
        #expect(AgentProvider.id(for: "My Proxy", avoiding: ["my-proxy"]) == "my-proxy-2")
        #expect(AgentProvider.id(for: "!!!", avoiding: []) == "provider")
    }

    @Test func modelsComeFromTheRecordElseTheBundledFallback() {
        #expect(AgentProvider.anthropic.models.first?.id == "claude-sonnet-5-5")
        var google = AgentProvider.google
        google.modelIDs = ["gemini-x"]
        #expect(google.models.map(\.id) == ["gemini-x"])
        #expect(AgentProvider(id: "p", name: "P", style: .openai).models.isEmpty)
    }

    @Test func theModelListRequestFitsEachStyle() throws {
        let openai = try #require(ProviderModels.request(for: AgentProvider(id: "m", name: "M", style: .openai, baseURL: "https://api.mistral.ai/v1/", apiKey: "k", headers: ["x-org": "a"])))
        #expect(openai.url?.absoluteString == "https://api.mistral.ai/v1/models")
        #expect(openai.value(forHTTPHeaderField: "Authorization") == "Bearer k")
        #expect(openai.value(forHTTPHeaderField: "x-org") == "a")
        var anthropic = AgentProvider.anthropic
        anthropic.apiKey = "k"
        let a = try #require(ProviderModels.request(for: anthropic))
        #expect(a.url?.absoluteString == "https://api.anthropic.com/v1/models")
        #expect(a.value(forHTTPHeaderField: "x-api-key") == "k")
        var google = AgentProvider.google
        google.apiKey = "k"
        #expect(try #require(ProviderModels.request(for: google)).url?.absoluteString.contains("key=k") == true)
    }

    @Test func parsesEachStylesModelList() throws {
        let openai = Data(#"{"data":[{"id":"b"},{"id":"a"},{"id":"a"}]}"#.utf8)
        #expect(try ProviderModels.parse(openai, style: .openai) == ["a", "b"])
        let google = Data(#"{"models":[{"name":"models/gemini-x","supportedGenerationMethods":["generateContent"]},{"name":"models/embed","supportedGenerationMethods":["embedContent"]}]}"#.utf8)
        #expect(try ProviderModels.parse(google, style: .google) == ["gemini-x"])
        #expect(throws: ProviderModels.Failure.self) { try ProviderModels.parse(Data("[]".utf8), style: .openai) }
    }
}
