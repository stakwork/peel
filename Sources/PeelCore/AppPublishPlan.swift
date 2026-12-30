import Foundation

/// What publishing an app on this Mac to a linked server would do, as Peel's
/// strut answers (`GET /apps/:name/publish`, strut's src/packages/publish-app.ts).
public struct AppPublishPlan: Sendable, Equatable, Decodable {
    public enum State: String, Sendable, Decodable {
        /// Not there yet; there and changed here since; there as it is here;
        /// sent, and waiting for an admin there.
        case new, changed, same, waiting
    }

    public let state: State
    /// Everyone there has it at once, rather than once an admin there accepts it.
    public let isLive: Bool
    /// With `new`: the server has an app of this title already.
    public let isAnother: Bool
    /// With `new`: what the app keeps for everyone starts empty there.
    public let startsEmpty: Bool
    /// Why the server would not take it, in words.
    public let refusal: String?

    /// Nil for an answer that is none.
    public init?(reply: Data) {
        guard let plan = try? JSONDecoder().decode(AppPublishPlan.self, from: reply) else { return nil }
        self = plan
    }

    private enum Key: String, CodingKey { case state, lands, another, startsEmpty, refused }
    private struct Refused: Decodable { let message: String }

    public init(from decoder: any Decoder) throws {
        let json = try decoder.container(keyedBy: Key.self)
        state = try json.decode(State.self, forKey: .state)
        isLive = try json.decode(String.self, forKey: .lands) == "live"
        isAnother = try json.decodeIfPresent(Bool.self, forKey: .another) ?? false
        startsEmpty = try json.decodeIfPresent(Bool.self, forKey: .startsEmpty) ?? false
        refusal = try json.decodeIfPresent(Refused.self, forKey: .refused).map { TextLine.clean($0.message, max: 300) }
    }
}

/// How publishing one went.
public struct AppPublished: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case live
        /// Sent, for an admin there to accept.
        case waiting
        /// There, but not open yet: an admin there has something to do first.
        case needsAdmin
        /// There, and did not start: why.
        case failed(String)
    }

    /// The app's name now, here and there.
    public let name: String
    public let outcome: Outcome

    public init(name: String, outcome: Outcome) {
        self.name = name
        self.outcome = outcome
    }
}
