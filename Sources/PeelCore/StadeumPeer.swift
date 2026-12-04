import Foundation

/// A strut Peel puts on file as a peer (a linked Stadeum server's, see
/// `BoxLink.strutRecord`): strut's `PUT /peers/:id` body and its id, which
/// the person types as `@<id>`.
public struct StadeumPeer: Codable, Sendable, Equatable {
    public var id: String
    public var baseUrl: String
    public var token: String
    public var label: String?
    public var description: String?
    public var repos: [String]?

    public init(id: String, baseUrl: String, token: String, label: String? = nil, description: String? = nil, repos: [String]? = nil) {
        self.id = id
        self.baseUrl = baseUrl
        self.token = token
        self.label = label
        self.description = description
        self.repos = repos
    }

    /// What the person reads: its label, or its id.
    public var name: String { Self.name(label: label, id: id) }

    /// A workspace's label cleaned for showing, or its id when it has none.
    public static func name(label: String?, id: String) -> String {
        let label = label.map { TextLine.clean($0, max: TextLine.maxName) } ?? ""
        return label.isEmpty ? TextLine.clean(id, max: TextLine.maxName) : label
    }

    /// The org a call in a chat brings Jamie from (docs/hive-calls.md):
    /// `picked`, the peer id chosen there ("" for No Jamie), while it is
    /// among `peers`; with nothing picked, the org whose swarm a tribe's
    /// `app_url` or `second_brain_url` is on, as the official apps choose;
    /// else none.
    public static func jamie(picked: String?, pages: [String?], in peers: [StadeumPeer]) -> StadeumPeer? {
        if let picked { return peers.first { $0.id == picked } }
        let swarms = pages.compactMap { $0.flatMap { Self.swarm(of: $0) } }
        return swarms.lazy.compactMap { name in peers.first { Self.swarm(of: $0.baseUrl) == name } }.first
    }

    /// A swarm's name: the first label of an address's host
    /// (`swarm38.sphinx.chat` → `swarm38`); nil for a host of one label.
    static func swarm(of address: String) -> String? {
        guard let host = URL(string: address)?.host?.lowercased() else { return nil }
        let labels = host.split(separator: ".")
        return labels.count > 1 ? String(labels[0]) : nil
    }
}
