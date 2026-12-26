import Foundation
import PeelCore

/// How a local proposal's card stands here, beyond the record: waiting on you
/// with the buttons, or answered on this Mac (how, from the request's result:
/// nil while the Mac has not), the record to follow.
public enum ProposalStance: Equatable, Sendable {
    case waiting
    case answered(ControlEnvelope.Status?)
}

/// What a local proposal's card shows of where it stands, from the record as
/// kept and its stance here.
public enum ProposalCardState: Equatable, Sendable {
    /// Pending and yours to answer here.
    case waiting
    /// Pending; this Mac's card is not up (not asked again yet), or it is being decided elsewhere.
    case pending
    /// Answered here; strut is being told.
    case telling(accepted: Bool)
    /// Accepted: the step runs.
    case running
    case applied
    case rejected
    case failed
    /// Its card ran out while it waited here.
    case expired
    /// strut no longer has it.
    case gone
    /// Not this person's to see.
    case notYours
    /// Its record never read.
    case unreadable

    /// The badge's word; none while it waits on you (the buttons say it).
    public var label: String? {
        switch self {
        case .waiting: nil
        case .pending: String(localized: "Pending", table: "Shared")
        case .telling(let accepted): accepted ? String(localized: "Accepting…", table: "Shared") : String(localized: "Rejecting…", table: "Shared")
        case .running: String(localized: "Running…", table: "Shared")
        case .applied: String(localized: "Applied", table: "Shared")
        case .rejected: String(localized: "Rejected", table: "Shared")
        case .failed: String(localized: "Failed", table: "Shared")
        case .expired: String(localized: "Expired", table: "Shared")
        case .gone: String(localized: "Gone", table: "Shared")
        case .notYours: String(localized: "Not yours", table: "Shared")
        case .unreadable: String(localized: "Unread", table: "Shared")
        }
    }

    /// Something is under way: a spinner beside the word.
    public var isWorking: Bool {
        switch self {
        case .telling, .running: true
        default: false
        }
    }

    public init(of proposal: KeptProposal, stance: ProposalStance, at now: Date) {
        switch proposal.ending {
        case .gone?: self = .gone; return
        case .forbidden?: self = .notYours; return
        case .unreadable?: self = .unreadable; return
        case .final?, nil: break
        }
        switch proposal.record.status {
        case .applied: self = .applied; return
        case .rejected: self = .rejected; return
        case .failed: self = .failed; return
        case .accepted: self = .running; return
        case .pending: break
        }
        // Past the card's time with no word from strut: whatever was answered here, it waits on strut now.
        let expired = proposal.isExpired(at: now)
        if case .answered(let status) = stance, let status {
            switch status {
            case .done: self = expired ? .pending : .telling(accepted: true)
            case .denied: self = expired ? .pending : .telling(accepted: false)
            case .expired: self = .expired
            case .failed, .unknown: self = .pending
            }
            return
        }
        if expired {
            self = .expired
            return
        }
        self = stance == .waiting ? .waiting : .pending
    }

    /// The line under the facts once it is over, or on its way; the watch's
    /// note says why for gone, not yours and unreadable.
    public func outcomeLine(record: ProposalRecord) -> String? {
        switch self {
        case .waiting, .telling, .running, .gone, .notYours, .unreadable: return nil
        case .pending: return String(localized: "Waiting for a decision.", table: "Shared")
        case .applied:
            return record.result?.at.map { String(localized: "Done at \(Formatting.time($0)).", table: "Shared") }
                ?? String(localized: "Done.", table: "Shared")
        case .rejected:
            return record.decision?.reason.map { String(localized: "Not done: \($0)", table: "Shared") } ?? String(localized: "Not done.", table: "Shared")
        case .failed:
            return record.result?.error.map { String(localized: "The step did not work: \($0)", table: "Shared") }
                ?? String(localized: "The step did not work.", table: "Shared")
        case .expired: return String(localized: "The card ran out before it was answered; nothing was done.", table: "Shared")
        }
    }

    /// When the card says something else without a new read: the second its
    /// request runs out, while it waits.
    public static func changesAt(_ proposal: KeptProposal) -> Date? {
        guard proposal.record.isOpen, !proposal.isOver else { return nil }
        if let notAfter = proposal.notAfter { return Date(timeIntervalSince1970: TimeInterval(notAfter + 1)) }
        return nil
    }
}
