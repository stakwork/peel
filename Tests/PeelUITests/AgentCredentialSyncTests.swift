import AgentKit
import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The agent's credential as the preferences sync reads it.
struct AgentCredentialSyncTests {
    private func sync(_ credential: AgentCredential?) throws -> AgentCredentialSync {
        let item = MemoryItem(try credential.map { try JSONEncoder().encode($0) })
        return AgentCredentialSync(item: item) {}
    }

    @Test func aBuiltInIsReadForTheFile() throws {
        let read = try sync(AgentCredential(provider: .google, model: "gemini-4-argon", apiKey: "g-key")).read()
        #expect(read?.provider == .google)
        #expect(read?.apiKey == "g-key")
        #expect(try sync(nil).read() == nil)
    }

    /// Nil would read as nothing connected, and a newer key in the file
    /// would then replace the person's own provider.
    @Test func anAddedProviderIsNeverReadAsNothingConnected() throws {
        let proxy = AgentProvider(id: "my-proxy", name: "My proxy", style: .openai, baseURL: "https://proxy.example/v1", apiKey: "p-key")
        let reader = try sync(AgentCredential(provider: proxy, model: "llama-4"))
        #expect(throws: AgentCredentialSync.NotSynced.self) { try reader.read() }
        let keyless = AgentProvider(id: "ollama", name: "Ollama", style: .openai, baseURL: "http://localhost:11434/v1")
        #expect(throws: AgentCredentialSync.NotSynced.self) { try sync(AgentCredential(provider: keyless, model: "llama3")).read() }
    }
}
