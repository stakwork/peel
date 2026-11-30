import Foundation
import PeelCore

/// How a proposal's card stands here, beyond the record: waiting on you
/// with the buttons; answered on this Mac (how, from the request's result:
/// nil while the Mac has not), the record to follow; being decided on the
/// workspace or box, or answered in the tribe (the reply on its way); in a
/// tribe, someone else's to decide. The owner's answer in a tribe is the
/// record's own (`KeptProposal.answer`). The Mac's card (`ProposalCardView`)
/// and the iPhone's (`TribeProposalCard`) draw it alike.
public enum ProposalStance: Equatable, Sendable {
    case waiting
    case answered(ControlEnvelope.Status?)
    case deciding(accept: Bool)
    case theirs
}

/// What a proposal's card shows of where it stands, from the record as
/// kept and its stance here, on the Mac and the iPhone alike.
public enum ProposalCardState: Equatable, Sendable {
    /// Pending and yours to answer here.
    case waiting
    /// Pending; this Mac's card is not up (not asked again yet), or it is being decided elsewhere.
    case pending
    /// Pending, and in a tribe someone else's to decide: the owner's, or the person who asked.
    case theirs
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
        case .pending, .theirs: String(localized: "Pending", table: "Shared")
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
        if case .deciding(let accept) = stance {
            self = .telling(accepted: accept)
            return
        }
        if stance == .theirs {
            self = .theirs
            return
        }
        // The owner's reply in a tribe, until Jamie's word; the buttons again once it has waited too long.
        if let accept = proposal.answer, proposal.answeredAt != nil {
            self = proposal.isAnswerStale(at: now) ? .waiting : .telling(accepted: accept)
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
    public func outcomeLine(record: ProposalRecord, decider: TribeDecider) -> String? {
        switch self {
        case .waiting, .telling, .running, .gone, .notYours, .unreadable: return nil
        case .pending: return String(localized: "Waiting for a decision.", table: "Shared")
        case .theirs: return decider.line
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

    /// Under a tribe's card the owner answered that Jamie has not ended in time.
    public static var noAnswerYet: String {
        String(localized: "No answer yet: the reply may not have reached Jamie. You can answer again.", table: "Shared")
    }

    /// When the card says something else without a new read: the second its
    /// request runs out, while it waits; in a tribe, when the owner's reply
    /// has waited long enough on Jamie's word.
    public static func changesAt(_ proposal: KeptProposal) -> Date? {
        guard proposal.record.isOpen, !proposal.isOver else { return nil }
        if let notAfter = proposal.notAfter { return Date(timeIntervalSince1970: TimeInterval(notAfter + 1)) }
        return proposal.answerStaleAt?.addingTimeInterval(1)
    }
}

/// How a card on a tribe's post stands for this reader, the Mac's and the
/// iPhone's alike: the proposal as kept, who answers it (`TribeDecider`: the
/// person strut's record names, or with none read a workspace's tribe's
/// owner; on a box only the person it names), whether this reader may, and
/// its stance here.
public struct TribeCardStanding: Sendable {
    public let proposal: KeptProposal
    public let decider: TribeDecider
    public let canAnswer: Bool
    public let stance: ProposalStance
}

extension ProposalWatch {
    /// The card of proposal `key` under the post `post` (its uuid), for a
    /// reader who owns the tribe (`isOwner`) or not; nil when that post is
    /// not its card's (a later post claiming one draws none).
    public func tribeCard(_ key: ProposalKey, on post: String?, isOwner: Bool) -> TribeCardStanding? {
        guard let post, let proposal = kept[key], proposal.post?.uuid == post else { return nil }
        let decider = tribeDecider(key)
        let canAnswer = decider.answers(isOwner: isOwner)
        let stance: ProposalStance = deciding[key].map { .deciding(accept: $0) } ?? (canAnswer ? .waiting : .theirs)
        return TribeCardStanding(proposal: proposal, decider: decider, canAnswer: canAnswer, stance: stance)
    }
}
