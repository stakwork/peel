import Testing
@testable import PeelCore
@testable import PeelUI

/// Where a call's Jamie comes from in a tribe: the call menu's pick, else
/// the tribe's "Answers from".
@MainActor
struct CallJamieSourceTests {
    @Test func theCallPickWinsOverAnswersFrom() {
        #expect(AppModel.callSource(pick: "acme", answersFrom: .box("https://lab.example/")) == "acme")
        // "No Jamie" picked for calls stays no Jamie, whatever the tribe's Jamie answers from.
        #expect(AppModel.callSource(pick: "", answersFrom: .org("acme")) == "")
    }

    @Test func withNoCallPickATribeTakesAnswersFrom() {
        #expect(AppModel.callSource(pick: nil, answersFrom: .org("acme")) == "acme")
        #expect(AppModel.callSource(pick: nil, answersFrom: .box("https://lab.example/")) == "box:https://lab.example/")
    }

    /// Nil leaves it to the tribe's own org, as before.
    @Test func noJamieOrStillAskingLeavesTheTribesOwnOrg() {
        #expect(AppModel.callSource(pick: nil, answersFrom: .noJamie) == nil)
        #expect(AppModel.callSource(pick: nil, answersFrom: nil) == nil)
    }
}
