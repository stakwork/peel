import Foundation
import os
import Testing
@testable import PeelCore
@testable import PeelUI

/// The person's own apps on Peel's own strut, as Apps lists them
/// (`LocalApps`): read through the Mac's strut, which may be starting
/// again or gone when the answer comes.
@MainActor
struct LocalAppsTests {
    private nonisolated static func app(_ name: String) -> WorkspaceApp { WorkspaceApp(peer: nil, name: name, title: name, about: nil) }

    /// A read lists them A to Z. One that fails keeps what was listed
    /// (strut starting again is no empty list), as does one whose strut is
    /// no longer the one asked (`still`); closing the account lists none.
    @Test func aReadListsThemAndOneThatCannotBeKeepsTheLast() async {
        let apps = LocalApps()
        let (zed, board, late) = (Self.app("zed"), Self.app("board"), Self.app("late"))
        await apps.read(own: { [zed, board] })?.value
        #expect(apps.apps.map(\.name) == ["board", "zed"] && !apps.readingApps)
        await apps.read(own: { throw PeelError("strut is starting") })?.value
        #expect(apps.apps.map(\.name) == ["board", "zed"] && !apps.readingApps)
        await apps.read(own: { [late] }, still: { false })?.value
        #expect(apps.apps.map(\.name) == ["board", "zed"])
        apps.close()
        #expect(apps.apps.isEmpty && !apps.readingApps)
    }

    /// Asked again for the same strut while a read of it is under way (the
    /// rail, a peer sync and Apps opening all ask at launch), it joins that
    /// read; with no key (Refresh), a new one starts.
    @Test func aReadAskedAgainWithTheSameKeyJoinsTheOneUnderWay() async {
        let apps = LocalApps()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let own: @Sendable () async throws -> [WorkspaceApp] = {
            calls.withLock { $0 += 1 }
            try await Task.sleep(for: .milliseconds(40))
            return [Self.app("board")]
        }
        let first = apps.read(own: own, key: "strut-1")
        let second = apps.read(own: own, key: "strut-1")
        #expect(first != nil && first == second && apps.readingApps)
        await first?.value
        #expect(calls.withLock { $0 } == 1 && apps.apps.map(\.name) == ["board"])
        let waiting = apps.read(own: own, key: "strut-1")
        let forced = apps.read(own: own)
        #expect(forced != waiting)
        await forced?.value
        #expect(calls.withLock { $0 } == 3 && !apps.readingApps)
    }
}
