import Foundation

/// Decides whether the call may restart the microphone on its own. A safety
/// net: a device change switches devices on the same track, and a restart is
/// only the last resort (a silent microphone, a publication that is gone).
/// A restart unpublishes the track, so everyone sees the person muted, and
/// it can make a Bluetooth headset change profile, which notifies a device
/// change and asks for another restart. The gate refuses a restart while one
/// runs, shortly after one, and once too many have run in a minute. A
/// person's own choice is recorded with `begin(at:automatic:)` but is never
/// refused.
public struct MicRestartGate: Sendable {
    /// Why an automatic restart is refused.
    public enum Refusal: String, Sendable {
        case inFlight = "a restart is already running"
        case cooldown = "restarted a moment ago"
        case budget = "too many restarts in the last minute"
    }

    /// How long after a restart starts or ends the next one waits.
    public let cooldown: Duration
    /// How many automatic restarts fit in `window`.
    public let budget: Int
    public let window: Duration

    private var inFlight = false
    private var lastStart: ContinuousClock.Instant?
    private var lastEnd: ContinuousClock.Instant?
    private var automaticStarts: [ContinuousClock.Instant] = []

    public init(cooldown: Duration = .seconds(8), budget: Int = 3, window: Duration = .seconds(60)) {
        self.cooldown = cooldown
        self.budget = budget
        self.window = window
    }

    /// Why an automatic restart may not run at `now`, or nil if it may.
    public func refusal(at now: ContinuousClock.Instant) -> Refusal? {
        if inFlight { return .inFlight }
        if let last = [lastStart, lastEnd].compactMap({ $0 }).max(), last.duration(to: now) < cooldown {
            return .cooldown
        }
        if automaticStarts.filter({ $0.duration(to: now) < window }).count >= budget { return .budget }
        return nil
    }

    /// Marks a restart as started. Ask `refusal(at:)` first for an
    /// automatic one; a person's own choice passes `automatic: false` and
    /// does not use up the budget.
    public mutating func begin(at now: ContinuousClock.Instant, automatic: Bool = true) {
        inFlight = true
        lastStart = now
        if automatic {
            // Copied first: the closure may not read `self` while `automaticStarts` changes.
            let window = self.window
            automaticStarts.removeAll { $0.duration(to: now) >= window }
            automaticStarts.append(now)
        }
    }

    /// Marks the running restart as done.
    public mutating func end(at now: ContinuousClock.Instant) {
        inFlight = false
        lastEnd = now
    }
}
