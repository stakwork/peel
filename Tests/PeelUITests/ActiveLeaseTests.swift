import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport
@testable import PeelUI

/// The Mac's lease is held only while Peel is in front, open, not locked
/// and online: every other combination ends it.
struct ActiveLeaseTests {
    @Test(arguments: [AppModel.Phase.loading, .locked, .onboarding, .ready])
    func truthTable(phase: AppModel.Phase) {
        for isActive in [true, false] {
            for lockDue in [true, false] {
                for connected in [true, false] {
                    let expected = isActive && phase == .ready && !lockDue && connected
                    #expect(
                        ActiveLease.shouldBeActive(isActive: isActive, phase: phase, lockDue: lockDue, connected: connected)
                            == expected,
                        "active \(isActive), \(phase), lock due \(lockDue), connected \(connected)")
                }
            }
        }
    }

    @Test func onlyTheFullCombinationHoldsIt() {
        #expect(ActiveLease.shouldBeActive(isActive: true, phase: .ready, lockDue: false, connected: true))
        #expect(!ActiveLease.shouldBeActive(isActive: false, phase: .ready, lockDue: false, connected: true))
    }

    @Test func renewsWellInsideTheServersLeaseAndTheCapIsShort() {
        #expect(ActiveLease.interval == .seconds(25))
        #expect(ActiveLease.cap == .seconds(3))
    }

    /// On the Mac (`suspendsInBackground == false`), Cmd-Tab (`leftForeground` /
    /// `becameActive`) does not start connection verification, whereas waking
    /// from system sleep (`systemWillSleep` / `systemDidWake`) does.
    @MainActor
    @Test func macSleepAndWakeVerifiesConnectionWithoutRebuildingOnCmdTab() async throws {
        let temp = TempProfile()
        try FileManager.default.createDirectory(at: temp.url, withIntermediateDirectories: true)
        let profile = Profile(developmentAt: temp.url)
        let storage = try temp.storage()
        let engine = try testEngine(storage)
        let model = AppModel(platform: .stub(suspendsInBackground: false), profile: profile)
        model.phase = .ready
        await model.attach(engine)

        model.leftForeground()
        model.becameActive()
        #expect(model.verifyTask == nil)

        model.systemWillSleep()
        model.systemDidWake()
        let wakeVerify = model.verifyTask
        #expect(wakeVerify != nil)
        await wakeVerify?.value
        #expect(model.verifyTask == nil)

        await engine.close()
    }
}
