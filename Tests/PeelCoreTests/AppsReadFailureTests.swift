import Foundation
import Testing
@testable import PeelCore

/// Why a strut's apps could not be read (`AppsReadFailure`): which answers
/// mean the person lost access there, so what it listed goes.
struct AppsReadFailureTests {
    @Test func onlyARefusalOfAccessIsLostAccess() {
        #expect([401, 403, 404].allSatisfy { AppsReadFailure(status: $0).lostAccess })
        #expect(![nil, 408, 429, 500, 502].contains { AppsReadFailure(status: $0).lostAccess })
        #expect(AppsReadFailure(PeelError("offline")) == AppsReadFailure(status: nil))
    }
}
