import AgentKit
import Foundation
import PeelCore

/// The agent's credential for the preferences sync (`ai_agent_config`,
/// `docs/phases/11-preferences-sync.md` decision 11): the Keychain item
/// behind `Profile.agentCredential`, read and written whole as the agent's
/// own `KeptCredential` does, so a key that came from the file is the one
/// the agent answers with. The key passes through here for one sync only.
struct AgentCredentialSync: SyncedAgentCredential {
    let item: any SecretItem
    /// Called after a key from the file was kept, so the running agent
    /// reads it and hands it to strut as a manual connect does.
    let kept: @Sendable () -> Void

    /// A provider the person added is connected: the file cannot hold it, so
    /// the sync leaves the agent's key alone (as for a locked Keychain), never
    /// taking the file's key over it nor offering it.
    struct NotSynced: Error {}

    func read() throws -> AgentConfig? {
        guard let data = try item.read() else { return nil }
        let credential = try JSONDecoder().decode(AgentCredential.self, from: data)
        // Only a provider the official apps name is synced; the others stay on this device. Nil here
        // would read as nothing connected, and a newer key in the file would replace the connection.
        guard let provider = AgentConfig.Provider(rawValue: credential.provider.id) else { throw NotSynced() }
        guard !credential.apiKey.isEmpty else { return nil }
        return AgentConfig(provider: provider, apiKey: credential.apiKey, name: credential.agentName)
    }

    func keep(_ config: AgentConfig) throws {
        // The provider the file names, its record kept as the person has it here.
        let existing = try item.read().flatMap { try? JSONDecoder().decode(AgentCredential.self, from: $0) }
        var provider = existing?.providers.first { $0.id == config.provider.rawValue }
            ?? AgentProvider.defaults.first { $0.id == config.provider.rawValue }
            ?? .anthropic
        provider.apiKey = config.apiKey
        try item.write(JSONEncoder().encode(AgentCredential(
            provider: provider, model: provider.recommendedModel, providers: existing?.providers, agentName: config.name
        )))
        kept()
    }
}
