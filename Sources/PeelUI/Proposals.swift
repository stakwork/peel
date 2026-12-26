import Foundation
import Observation
import PeelCore

/// Peel's own local strut proposals (`ProposalRecord`, docs/agent-on-strut.md,
/// "Built: proposal cards"; `AppModel.proposals`): brought to the Mac by the
/// bridge as `approve` device requests and read from Peel's local strut
/// (`readLocal`, kept here by `DeviceActions` through `keep`). Each is kept
/// as last read (`Storage.keepProposal`), so a restart draws the cards on
/// their lines as they stood before the next read. No one pushes a change, so
/// this re-reads open local records until they are over.
@MainActor @Observable
public final class ProposalWatch {
    /// Every local proposal kept, by where it is and its id.
    public private(set) var kept: [ProposalKey: KeptProposal] = [:]
    /// What the last read said that the record does not, one line a card shows.
    public private(set) var notes: [ProposalKey: String] = [:]

    /// How Peel's own strut's record is read, installed by the Mac
    /// (`DeviceCards`); nil on a device with no strut, whose own cards are
    /// then only as last kept.
    @ObservationIgnored public var readLocal: (@Sendable (String) async throws -> ProposalRead)?
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }

    @ObservationIgnored private var storage: Storage?
    @ObservationIgnored private var byRequest: [String: ProposalKey] = [:]
    /// When each open local record is read again; none once it is over or expired.
    @ObservationIgnored private var due: [ProposalKey: Date] = [:]
    /// Reads of a record since its card was answered here, which pace the reads after it.
    @ObservationIgnored private var reads: [ProposalKey: Int] = [:]
    /// Reads of a record that got no answer in a row, for the backoff.
    @ObservationIgnored private var failures: [ProposalKey: Int] = [:]
    /// The writes to the store, off the main actor, each after the one
    /// before (its tail): what is read back is never older than what was
    /// written, and a reopen reads after every write.
    @ObservationIgnored private var writes: Task<Void, Never>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// An open card not yet answered here: a decision made elsewhere (strut's UI) shows within this.
    static let reReadEvery: TimeInterval = 30
    /// An accepted proposal: its step runs.
    static let runningEvery: TimeInterval = 5
    /// After an answer here, until the bridge's decide lands on the record; then every `reReadAfter`.
    static let answeredSteps: [TimeInterval] = [2, 4, 8, 15, 30]
    static let reReadAfter: TimeInterval = 10

    public init() {}

    // MARK: - Open and close

    /// The account opened: purges any previously cached server-originated
    /// proposals from storage, loads kept local proposals (after every write
    /// still on its way, so a close and reopen sees the latest), and starts
    /// the watch. A record kept meanwhile (a card asked as the account opens)
    /// is newer than the store's and stays.
    public func open(_ storage: Storage) async {
        close()
        self.storage = storage
        let generation = generation
        let now = now()
        let tail = writes
        let loaded = await Task.detached {
            await tail?.value
            try? storage.forgetServerProposals()
            return (try? storage.proposals()) ?? []
        }.value
        guard generation == self.generation, self.storage === storage else { return }
        for proposal in loaded where proposal.source == .local {
            guard kept[proposal.key] == nil else { continue }
            kept[proposal.key] = proposal
            if let request = proposal.request { byRequest[request] = proposal.key }
            schedule(proposal, at: now)
        }
        loop = Task { await run(generation) }
    }

    /// The account closed: nothing kept here (the store has it), nothing read.
    public func close() {
        generation += 1
        loop?.cancel()
        loop = nil
        nap?.cancel()
        nap = nil
        storage = nil
        kept = [:]
        byRequest = [:]
        due = [:]
        reads = [:]
        failures = [:]
        notes = [:]
    }

    // MARK: - What is kept

    /// Keeps `record` as read now for Peel's own strut's device request
    /// (`request`, running out at `notAfter`). Non-local proposals are ignored.
    /// A record read before is replaced (`KeptProposal.updated`); the request
    /// and its expiry stay once given.
    public func keep(_ record: ProposalRecord, source: ProposalSource, request: String? = nil, notAfter: Int64? = nil) {
        guard source == .local else { return }
        let now = now()
        let key = ProposalKey(source: source, id: record.id)
        var proposal = kept[key]?.updated(with: record, at: now)
            ?? KeptProposal(source: source, record: record, request: request, notAfter: notAfter, readAt: now)
        if proposal.request == nil, let request { proposal.request = request }
        if proposal.notAfter == nil, let notAfter { proposal.notAfter = notAfter }
        store(proposal, at: now)
    }

    /// The proposal whose card device request `request` is, as last read.
    public func kept(request: String) -> KeptProposal? {
        byRequest[request].flatMap { kept[$0] }
    }

    /// The Mac answered a card of Peel's own strut: the bridge tells strut
    /// within seconds, so the record is read soon and often until it moves.
    public func answered(request: String) {
        guard let key = byRequest[request], var proposal = kept[key], !proposal.isOver else { return }
        let now = now()
        proposal.answeredAt = now
        reads[key] = 0
        store(proposal, at: now)
        due[key] = now.addingTimeInterval(Self.answeredSteps[0])
        wake()
    }

    /// Keeps `proposal` in memory and, off the main actor, in the store, and
    /// sets its next read. One read again and the same but for when is only
    /// given its next read.
    private func store(_ proposal: KeptProposal, at now: Date) {
        let key = proposal.key
        let before = kept[key]
        var unchanged = false
        if var same = before {
            same.readAt = proposal.readAt
            unchanged = same == proposal
        }
        if !unchanged { kept[key] = proposal }
        if let request = proposal.request { byRequest[request] = key }
        schedule(proposal, at: now)
        guard !unchanged else { return }
        write(proposal)
        wake()
    }

    /// Writes `proposal` off the main actor (the engine may hold the
    /// database for a commit), after every write before it.
    private func write(_ proposal: KeptProposal) {
        guard let storage else { return }
        let previous = writes
        writes = Task.detached {
            await previous?.value
            do {
                try storage.keepProposal(proposal)
            } catch {
                Diagnostics.note(error: error)
            }
        }
    }

    /// When `proposal` is read again: soon and often after an answer here,
    /// every few seconds while its step runs, every half minute while its card
    /// waits on this Mac, never once it is over or its card has run out.
    private func schedule(_ proposal: KeptProposal, at now: Date) {
        let key = proposal.key
        guard proposal.source == .local, !proposal.isOver, !proposal.isExpired(at: now) else {
            due[key] = nil
            return
        }
        let interval: TimeInterval
        if proposal.record.status == .accepted {
            interval = Self.runningEvery
        } else if proposal.answeredAt != nil {
            let read = reads[key, default: 0]
            interval = read < Self.answeredSteps.count ? Self.answeredSteps[read] : Self.reReadAfter
        } else {
            interval = Self.reReadEvery
        }
        due[key] = now.addingTimeInterval(interval)
    }

    /// Peel is done with `proposal` though strut never said it was final:
    /// gone or forbidden.
    private func finish(_ proposal: KeptProposal, _ ending: KeptProposal.Ending, at now: Date) {
        var proposal = proposal
        proposal.ending = ending
        store(proposal, at: now)
    }

    // MARK: - The watch

    private func run(_ generation: Int) async {
        while !Task.isCancelled, generation == self.generation {
            await tick()
            guard !Task.isCancelled, generation == self.generation else { return }
            let delay = nextDelay()
            let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(delay)) }
            self.nap = nap
            await nap.value
            if self.nap == nap { self.nap = nil }
        }
    }

    /// The watch goes on now rather than after its nap.
    private func wake() {
        nap?.cancel()
    }

    /// Seconds until a local record is due a read; an hour at most, a second at least.
    private func nextDelay() -> TimeInterval {
        let now = now()
        let next = due.values.min() ?? .distantFuture
        return min(max(next.timeIntervalSince(now), 1), 3600)
    }

    /// One pass: every local record due a read. A read is claimed before it
    /// starts, so two passes never read one record at once.
    func tick() async {
        let generation = generation
        let now = now()
        for key in due.filter({ $0.value <= now }).keys.sorted(by: { $0.id < $1.id }) {
            due[key] = nil
            // A card whose time ran out meanwhile is over here, whatever strut would say.
            guard let proposal = kept[key], !proposal.isExpired(at: now) else { continue }
            await reRead(key)
            guard generation == self.generation else { return }
        }
    }

    /// Reads one local record again from Peel's own strut. Not answered: what
    /// is shown stays, and the next try waits longer. Gone, or forbidden:
    /// said, and over.
    private func reRead(_ key: ProposalKey) async {
        guard kept[key] != nil, key.source == .local, let read = readLocal else { return }
        let generation = generation
        let answer = try? await read(key.id)
        guard generation == self.generation, let current = kept[key] else { return }
        let now = now()
        reads[key, default: 0] += 1
        switch answer {
        case .record(let record, _)?:
            failures[key] = nil
            if notes[key] != nil { notes[key] = nil }
            keep(record, source: .local)
        case .gone?:
            notes[key] = String(localized: "strut no longer has this proposal.", table: "Shared")
            finish(current, .gone(now), at: now)
        case .forbidden?:
            notes[key] = String(localized: "You can't see this one here.", table: "Shared")
            finish(current, .forbidden(now), at: now)
        case nil:
            let failed = failures[key, default: 0] + 1
            failures[key] = failed
            due[key] = now.addingTimeInterval(Self.backoff(after: failed))
        }
    }

    /// How long a record's read waits after `failed` reads in a row got no answer.
    private static func backoff(after failed: Int) -> TimeInterval {
        min(60, 5 * pow(2, Double(failed - 1)))
    }
}
