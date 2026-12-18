import Testing
@testable import PeelCore
@testable import PeelUI

/// Where a call's Jamie comes from in a chat: the one chosen for that chat
/// (the last call's, or changed since), else, before any was chosen there,
/// a tribe's "Answers from".
@MainActor
struct CallJamieSourceTests {
    @Test func theChosenJamieWinsOverAnswersFrom() {
        #expect(AppModel.callSource(chosen: "box:https://shop.example/", answersFrom: .box("https://lab.example/")) == "box:https://shop.example/")
        // No Jamie chosen stays No Jamie, whatever the tribe's Jamie answers from.
        #expect(AppModel.callSource(chosen: "", answersFrom: .box("https://lab.example/")) == "")
        #expect(AppModel.callSource(chosen: "box:https://lab.example/", answersFrom: .noJamie) == "box:https://lab.example/")
    }

    @Test func beforeAnyIsChosenATribeTakesAnswersFrom() {
        #expect(AppModel.callSource(chosen: nil, answersFrom: .box("https://lab.example/")) == "box:https://lab.example/")
    }

    /// With none chosen and no Jamie in the tribe, or while its servers are still being asked, the call has none.
    @Test func noJamieOrStillAskingBringsNone() {
        #expect(AppModel.callSource(chosen: nil, answersFrom: .noJamie) == nil)
        #expect(AppModel.callSource(chosen: nil, answersFrom: nil) == nil)
    }

    /// A Hive workspace's peer id names no box: it is no choice, so the
    /// tribe's Jamie decides rather than No Jamie for good.
    @Test func aHiveWorkspaceIsNoChoice() {
        #expect(AppModel.callSource(chosen: "acme", answersFrom: .box("https://lab.example/")) == "box:https://lab.example/")
        #expect(AppModel.callSource(chosen: "acme", answersFrom: .noJamie) == nil)
    }
}
