import Foundation
import PeelCore

/// What the bolt in Chats says about the connection, truthfully: a
/// connection that is up (`connected`) has not yet fetched what came while
/// the app was away, and until it has (`synced`) it is `syncing`. Derived
/// from the engine's `.connection` and `.caughtUp` events; reset when the
/// connection goes. A connection that is up but whose catch-up keeps failing
/// (`Engine.Event.syncFailing`) is `failing`: neither synced nor merely syncing.
public enum ConnectionHealth: Sendable, Equatable {
    case offline, syncing, synced, failing

    public init(connection: Engine.ConnectionState, caughtUp: Bool, failing: Bool = false) {
        guard connection == .connected else {
            self = .offline
            return
        }
        self = caughtUp ? .synced : failing ? .failing : .syncing
    }

    public var label: String {
        switch self {
        case .offline: String(localized: "Offline", table: "Shared")
        case .syncing: String(localized: "Syncing…", table: "Shared")
        case .synced: String(localized: "Connected", table: "Shared")
        case .failing: String(localized: "Reconnecting…", table: "Shared")
        }
    }
}

/// The notices in chats that tell of a connection failing at the time
/// (`Engine.connectionFailedNotice`: "the payment may have gone", or another
/// transient connection failure). Stored until the next send, they would stay
/// on screen long after the connection came back, so they are dropped once
/// synced, or on entering the chat once `staleAfter` old.
struct ConnectionNotices {
    static let staleAfter: TimeInterval = 60

    private var stamps: [String: (shown: String, at: Date)] = [:]

    /// `message` came for `chat` and `shown` is what was stored for it.
    mutating func noted(_ message: String, shown: String, in chat: String, transient: Bool = false, at now: Date = .now) {
        noted(shown: shown, in: chat, transient: transient || message.hasPrefix(Engine.connectionFailedNotice), at: now)
    }

    /// `shown` was stored for `chat`; tracks it when `transient` is true, else
    /// forgets any earlier connection notice for that chat.
    mutating func noted(shown: String, in chat: String, transient: Bool, at now: Date = .now) {
        stamps[chat] = transient ? (shown, now) : nil
    }

    /// Whether the notice `shown` for `chat` is a stale one of the connection's, to drop now.
    /// A notice that was replaced since (it is not the one noted) is left to be.
    mutating func isStale(_ shown: String?, in chat: String, synced: Bool, at now: Date = .now) -> Bool {
        guard let stamp = stamps[chat] else { return false }
        guard stamp.shown == shown else {
            stamps[chat] = nil
            return false
        }
        guard synced || now.timeIntervalSince(stamp.at) > Self.staleAfter else { return false }
        stamps[chat] = nil
        return true
    }

    /// Every chat whose currently shown notice is a stale connection notice, to drop now.
    mutating func staleChats(in notices: [String: String], synced: Bool, at now: Date = .now) -> [String] {
        Array(stamps.keys).filter { isStale(notices[$0], in: $0, synced: synced, at: now) }
    }
}
