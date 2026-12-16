import Foundation
import Testing
@testable import PeelUI

/// An open thread pauses while visiting another section (Automations,
/// Payments, Apps, Segments, Account) and reopens on coming back to its chat,
/// while switching chats or closing the thread leaves it closed.
struct ThreadNavigationTests {
    private static let chatA = "02aa"
    private static let chatB = "02bb"
    private static let threadA = ThreadRef(chat: chatA, uuid: "thread-1")
    private static let otherThreadA = ThreadRef(chat: chatA, uuid: "thread-2")

    private static let otherSections: [AppModel.Destination] = [
        .automations,
        .payments,
        .apps,
        .app(peer: "acme", name: "notes"),
        .boxApp(box: URL(string: "https://box.example")!, name: "notes"),
        .segments,
        .account,
    ]

    private static let chatsDestinations: [AppModel.Destination] = [
        .chat(chatA),
        .agent,
        .mentions,
        .threads,
    ]

    @Test(arguments: otherSections)
    func visitingAnotherSectionPausesAndReturningRestores(section: AppModel.Destination) {
        #expect(!section.isChats)
        let away = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: section, open: Self.threadA, paused: nil
        )
        #expect(away.open == nil)
        #expect(away.paused == Self.threadA)

        let back = AppModel.threadAfterMoving(
            from: section, to: .chat(Self.chatA), open: away.open, paused: away.paused
        )
        #expect(back.open == Self.threadA)
        #expect(back.paused == nil)
    }

    @Test func hoppingThroughSeveralSectionsKeepsThePausedThread() {
        var state = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: .automations, open: Self.threadA, paused: nil
        )
        #expect(state.open == nil && state.paused == Self.threadA)

        state = AppModel.threadAfterMoving(from: .automations, to: .payments, open: state.open, paused: state.paused)
        #expect(state.open == nil && state.paused == Self.threadA)

        state = AppModel.threadAfterMoving(from: .payments, to: .apps, open: state.open, paused: state.paused)
        #expect(state.open == nil && state.paused == Self.threadA)

        state = AppModel.threadAfterMoving(from: .apps, to: .account, open: state.open, paused: state.paused)
        #expect(state.open == nil && state.paused == Self.threadA)

        state = AppModel.threadAfterMoving(from: .account, to: .chat(Self.chatA), open: state.open, paused: state.paused)
        #expect(state.open == Self.threadA && state.paused == nil)
    }

    @Test func aClosedThreadIsNotReopenedOnReturn() {
        let away = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: .payments, open: nil, paused: nil
        )
        #expect(away.open == nil && away.paused == nil)

        let back = AppModel.threadAfterMoving(
            from: .payments, to: .chat(Self.chatA), open: away.open, paused: away.paused
        )
        #expect(back.open == nil && back.paused == nil)
    }

    @Test func switchingToAnotherChatClosesTheThread() {
        let switched = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: .chat(Self.chatB), open: Self.threadA, paused: nil
        )
        #expect(switched.open == nil && switched.paused == nil)
    }

    private static let nonReturningDestinations: [AppModel.Destination?] = [
        AppModel.Destination.chat(chatB),
        AppModel.Destination.mentions,
        AppModel.Destination.threads,
        AppModel.Destination.agent,
        nil,
    ]

    private static let leavingChatDestinations: [AppModel.Destination?] = [
        AppModel.Destination.mentions,
        AppModel.Destination.threads,
        AppModel.Destination.agent,
        nil,
    ]

    @Test(arguments: nonReturningDestinations)
    func leavingChatsForAnotherDestinationDropsThePausedThread(next: AppModel.Destination?) {
        let away = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: .automations, open: Self.threadA, paused: nil
        )
        let moved = AppModel.threadAfterMoving(
            from: .automations, to: next, open: away.open, paused: away.paused
        )
        #expect(moved.open == nil && moved.paused == nil)
    }

    @Test(arguments: leavingChatDestinations)
    func leavingAChatWithinChatsClosesTheThread(next: AppModel.Destination?) {
        let moved = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: next, open: Self.threadA, paused: nil
        )
        #expect(moved.open == nil && moved.paused == nil)
    }

    @Test func stayingInTheSameChatKeepsItsOpenThread() {
        let same = AppModel.threadAfterMoving(
            from: .chat(Self.chatA), to: .chat(Self.chatA), open: Self.threadA, paused: nil
        )
        #expect(same.open == Self.threadA && same.paused == nil)
    }

    @Test func anExplicitlyOpenThreadWinsOverAPausedOne() {
        let state = AppModel.threadAfterMoving(
            from: .automations, to: .chat(Self.chatA), open: Self.otherThreadA, paused: Self.threadA
        )
        #expect(state.open == Self.otherThreadA && state.paused == nil)
    }

    @Test(arguments: chatsDestinations)
    func chatsDestinationsBelongToChats(destination: AppModel.Destination) {
        #expect(destination.isChats)
    }
}
