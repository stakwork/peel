import AgentKit
import Foundation
import Testing
@testable import PeelTestSupport

/// A service's model list asked from a loopback stub, as Connect asks it: the
/// request carries the person's API key, so nothing of it may be cached.
struct ProviderModelsTests {
    private func provider(at stub: HTTPStub, _ style: AgentProvider.Style = .openai) -> AgentProvider {
        AgentProvider(id: "p", name: "P", style: style, baseURL: "http://127.0.0.1:\(stub.port)/v1", apiKey: "the-key")
    }

    @Test func theKeyIsSentAndNotCached() async throws {
        let stub = try await HTTPStub { _ in #"{"data":[{"id":"m"}]}"# }
        defer { stub.stop() }
        let provider = provider(at: stub)
        #expect(try await ProviderModels.fetch(for: provider) == ["m"])
        #expect(stub.requests.count == 1 && stub.requests[0].contains("Bearer the-key"))
        #expect(URLCache.shared.cachedResponse(for: try #require(ProviderModels.request(for: provider))) == nil)
    }

    /// `URLSession` takes only `Authorization` out of a request it sends on to another host.
    @Test func aRedirectDoesNotTakeTheKeyElsewhere() async throws {
        let elsewhere = try await HTTPStub { _ in #"{"data":[]}"# }
        defer { elsewhere.stop() }
        let stub = try await HTTPStub(location: "http://127.0.0.1:\(elsewhere.port)/v1/models") { _, _ in (302, "") }
        defer { stub.stop() }
        await #expect(throws: ProviderModels.Failure.self) { try await ProviderModels.fetch(for: provider(at: stub, .google)) }
        #expect(stub.requests.count == 1 && elsewhere.requests.isEmpty)
    }
}
