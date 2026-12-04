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
}
