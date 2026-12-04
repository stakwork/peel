import Foundation
import Testing
@testable import PeelCore

/// How a read of a server's apps fails, and the person's own apps listed first.
struct AppsReadFailureTests {
    private func app(_ peer: String?, _ name: String) -> WorkspaceApp {
        WorkspaceApp(peer: peer, name: name, title: name, about: nil)
    }

    @Test func theOwnAppsComeFirstThenEachAToZ() {
        let listed = WorkspaceApp.ownFirst([app("acme", "alpha"), app(nil, "zed"), app("acme", "beta"), app(nil, "mine")])
        #expect(listed.map(\.id) == ["mine", "zed", "@acme/alpha", "@acme/beta"])
    }

    @Test func onlyARefusalOfAccessIsLostAccess() {
        #expect([401, 403, 404].allSatisfy { AppsReadFailure(status: $0).lostAccess })
        #expect(![nil, 408, 429, 500, 502].contains { AppsReadFailure(status: $0).lostAccess })
        #expect(AppsReadFailure(PeelError("offline")) == AppsReadFailure(status: nil))
        #expect(AppsReadFailure(AppsReadFailure(status: 403)) == AppsReadFailure(status: 403))
    }
}
