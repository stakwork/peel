import Testing
@testable import PeelCore

/// The call restarts its microphone on its own only so often (`MicRestartGate`).
struct MicRestartGateTests {
    private let t0 = ContinuousClock.now

    @Test func refusesWhileOneIsRunning() {
        var gate = MicRestartGate()
        #expect(gate.refusal(at: t0) == nil)
        gate.begin(at: t0)
        #expect(gate.refusal(at: t0 + .seconds(30)) == .inFlight)
    }

    @Test func cooldownRunsFromTheEndOfALongRestart() {
        var gate = MicRestartGate()
        gate.begin(at: t0)
        gate.end(at: t0 + .seconds(10))
        #expect(gate.refusal(at: t0 + .seconds(15)) == .cooldown)
        #expect(gate.refusal(at: t0 + .seconds(18)) == nil)
    }

    @Test func budgetRunsOutAndRecovers() {
        var gate = MicRestartGate(cooldown: .seconds(1), budget: 3, window: .seconds(60))
        for i in 0..<3 {
            let start = t0 + .seconds(i * 10)
            #expect(gate.refusal(at: start) == nil)
            gate.begin(at: start)
            gate.end(at: start + .seconds(1))
        }
        #expect(gate.refusal(at: t0 + .seconds(40)) == .budget)
        #expect(gate.refusal(at: t0 + .seconds(61)) == nil)
    }

    @Test func aPersonsChoiceIsRecordedButNotCounted() {
        var gate = MicRestartGate(cooldown: .seconds(1), budget: 1, window: .seconds(60))
        gate.begin(at: t0, automatic: false)
        gate.end(at: t0 + .seconds(1))
        #expect(gate.refusal(at: t0 + .seconds(1)) == .cooldown)
        #expect(gate.refusal(at: t0 + .seconds(3)) == nil)
    }
}
