import Foundation
import PeelCore
@testable import PeelTestSupport
import Testing
@testable import PeelUI

/// What the bolt says: green only once the connection has caught up, and
/// the notices of a connection failing going stale.
struct ConnectionHealthTests {
    @Test func offlineAndConnectingAreOfflineWhateverWasCaughtUp() {
        #expect(ConnectionHealth(connection: .offline(retryIn: 4), caughtUp: true) == .offline)
        #expect(ConnectionHealth(connection: .connecting, caughtUp: false) == .offline)
    }

    @Test func connectedIsSyncingUntilCaughtUp() {
        #expect(ConnectionHealth(connection: .connected, caughtUp: false) == .syncing)
        #expect(ConnectionHealth(connection: .connected, caughtUp: true) == .synced)
    }

    @Test(arguments: [
        Engine.ConnectionState.connected, .connecting, .offline(retryIn: nil), .offline(retryIn: 8),
    ])
    func neverSyncedUnlessCaughtUp(connection: Engine.ConnectionState) {
        #expect(ConnectionHealth(connection: connection, caughtUp: false) != .synced)
    }

    @Test func aConnectedCatchUpThatKeepsFailingIsFailingUntilCaughtUp() {
        #expect(ConnectionHealth(connection: .connected, caughtUp: false, failing: true) == .failing)
        #expect(ConnectionHealth(connection: .connected, caughtUp: true, failing: true) == .synced)
        #expect(ConnectionHealth(connection: .connecting, caughtUp: false, failing: true) == .offline)
        #expect(ConnectionHealth.failing != .synced)
        #expect(ConnectionHealth.failing.label == "Reconnecting…")
    }

    @Test func syncingSaysSo() {
        #expect(ConnectionHealth.syncing.label == "Syncing…")
        #expect(ConnectionHealth.synced.label == "Connected")
    }

    private let sent = "The connection failed while sending; the payment may have gone. It stays unconfirmed"

    @Test func aFreshNoticeOfAFailedConnectionStaysUntilStaleOrSynced() {
        var notices = ConnectionNotices()
        let now = Date(timeIntervalSince1970: 1_000)
        notices.noted(sent, shown: "shown", in: "chat", at: now)
        let stale1 = notices.isStale("shown", in: "chat", synced: false, at: now.addingTimeInterval(10))
        #expect(!stale1)
        let stale2 = notices.isStale("shown", in: "chat", synced: false, at: now.addingTimeInterval(ConnectionNotices.staleAfter + 1))
        #expect(stale2)
        // Dropped once: nothing is left to drop.
        let stale3 = notices.isStale("shown", in: "chat", synced: true, at: now)
        #expect(!stale3)
    }

    @Test func aSyncedConnectionDropsTheNotice() {
        var notices = ConnectionNotices()
        let now = Date(timeIntervalSince1970: 1_000)
        notices.noted(sent, shown: "shown", in: "chat", at: now)
        let stale4 = notices.isStale("shown", in: "chat", synced: true, at: now)
        #expect(stale4)
    }

    @Test func otherNoticesAndReplacedOnesAreLeftAlone() {
        var notices = ConnectionNotices()
        let now = Date(timeIntervalSince1970: 1_000)
        let later = now.addingTimeInterval(600)
        notices.noted("A message could not be read: x", shown: "other", in: "a", at: now)
        let stale5 = notices.isStale("other", in: "a", synced: true, at: later)
        #expect(!stale5)
        notices.noted(sent, shown: "shown", in: "b", at: now)
        let stale6 = notices.isStale("Could not send.", in: "b", synced: true, at: later)
        #expect(!stale6)
        let stale7 = notices.isStale("shown", in: "b", synced: true, at: later)
        #expect(!stale7)
    }

    @Test func transientConnectionNoticesDropOnceSyncedAcrossAllChats() {
        var notices = ConnectionNotices()
        let now = Date(timeIntervalSince1970: 1_000)
        notices.noted("Not delivered: not connected to the server", shown: "Not delivered: not connected to the server.", in: "a", transient: true, at: now)
        notices.noted(shown: "Could not send. Not connected to the server.", in: "b", transient: true, at: now)
        notices.noted("Not delivered: the balance is not enough for that", shown: "Not delivered: the balance is not enough for that.", in: "c", transient: false, at: now)
        let current = [
            "a": "Not delivered: not connected to the server.",
            "b": "Could not send. Not connected to the server.",
            "c": "Not delivered: the balance is not enough for that.",
        ]
        // Still offline and fresh: nothing drops yet.
        #expect(notices.staleChats(in: current, synced: false, at: now.addingTimeInterval(10)).isEmpty)
        // Synced: both transient connection notices drop, sticky refusal stays.
        let dropped = Set(notices.staleChats(in: current, synced: true, at: now.addingTimeInterval(10)))
        #expect(dropped == ["a", "b"])
        // Already cleared: nothing left to drop.
        #expect(notices.staleChats(in: current, synced: true, at: now.addingTimeInterval(10)).isEmpty)
    }

    @Test func aReplacedTransientNoticeIsLeftAlone() {
        var notices = ConnectionNotices()
        let now = Date(timeIntervalSince1970: 1_000)
        notices.noted(shown: "Could not send. Not connected to the server.", in: "a", transient: true, at: now)
        let current = ["a": "Set your name before sending messages"]
        #expect(notices.staleChats(in: current, synced: true, at: now).isEmpty)
    }

    @Test func serverCheckNoticeClearsOnReconnectCatchUpAndLiveMessages() {
        let message = Message.fixture(uuid: "m1", content: "hello")
        #expect(AppModel.clearsServerCheckNotice(.connection(.connected)))
        #expect(AppModel.clearsServerCheckNotice(.serverCheckRecovered))
        #expect(AppModel.clearsServerCheckNotice(.caughtUp))
        #expect(AppModel.clearsServerCheckNotice(.message(message, .live)))

        #expect(!AppModel.clearsServerCheckNotice(.connection(.connecting)))
        #expect(!AppModel.clearsServerCheckNotice(.connection(.offline(retryIn: 2))))
        #expect(!AppModel.clearsServerCheckNotice(.message(message, .history)))
        #expect(!AppModel.clearsServerCheckNotice(.message(message, .restore)))
        #expect(!AppModel.clearsServerCheckNotice(.serverCheckError("coming online: not connected to the server")))
    }
}
