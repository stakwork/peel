import Testing
@testable import PeelCore
@testable import PeelUI

/// Where a call's Jamie comes from in a tribe: the call menu's pick, else
/// the tribe's "Answers from".
@MainActor
struct CallJamieSourceTests {
    @Test func theCallPickWinsOverAnswersFrom() {
        #expect(AppModel.callSource(pick: "box:https://shop.example/", answersFrom: .box("https://lab.example/")) == "box:https://shop.example/")
        // "No Jamie" picked for calls stays no Jamie, whatever the tribe's Jamie answers from.
        #expect(AppModel.callSource(pick: "", answersFrom: .box("https://lab.example/")) == "")
    }

    @Test func withNoCallPickATribeTakesAnswersFrom() {
        #expect(AppModel.callSource(pick: nil, answersFrom: .box("https://lab.example/")) == "box:https://lab.example/")
    }

    /// With no pick and no Jamie in the tribe, or while its servers are still being asked, the call has none.
    @Test func noJamieOrStillAskingBringsNone() {
        #expect(AppModel.callSource(pick: nil, answersFrom: .noJamie) == nil)
        #expect(AppModel.callSource(pick: nil, answersFrom: nil) == nil)
    }

    /// A pick an earlier build kept for a Hive workspace (its peer id) is
    /// no pick: the chat's calls take the tribe's Jamie, where read as a
    /// pick it would have said No Jamie for good.
    @Test func aPickKeptForAHiveWorkspaceIsNoPick() {
        #expect(AppModel.callSource(pick: "acme", answersFrom: .box("https://lab.example/")) == "box:https://lab.example/")
        #expect(AppModel.callSource(pick: "acme", answersFrom: .noJamie) == nil)
    }

    /// With no chat pick and no tribe Jamie, the last started call's Stadeum is restored.
    @Test func lastUsedRestoresWhenChatHasNoPickOrTribeJamie() {
        #expect(AppModel.callSource(pick: nil, answersFrom: nil, lastUsed: "box:https://lab.example/") == "box:https://lab.example/")
        #expect(AppModel.callSource(pick: nil, answersFrom: .noJamie, lastUsed: "box:https://lab.example/") == "box:https://lab.example/")
        #expect(AppModel.callSource(pick: nil, answersFrom: nil, lastUsed: "") == "")
        // A chat pick or tribe "Answers from" still wins over lastUsed.
        #expect(AppModel.callSource(pick: "", answersFrom: nil, lastUsed: "box:https://lab.example/") == "")
        #expect(AppModel.callSource(pick: nil, answersFrom: .box("https://shop.example/"), lastUsed: "box:https://lab.example/") == "box:https://shop.example/")
        // A legacy Hive peer id in lastUsed is ignored.
        #expect(AppModel.callSource(pick: nil, answersFrom: nil, lastUsed: "acme") == nil)
    }
}
