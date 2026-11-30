import PeelCore
import PeelUI
import SwiftUI

/// A strut proposal's card in the agent chat (`ProposalRecord`,
/// docs/agent-on-strut.md, "Built: proposal cards"): `Callout`'s box with
/// the title, where it is, what the step read, the facts the person
/// decides on (`Fact`'s rows on the chat's inset card; a field with
/// `danger` tinted as a loss, the one red), the model's reason apart, and
/// either the card's own two buttons or how it ended, as a badge at the top right.
/// One renderer for every step, Peel's own strut's (on its request's line,
/// `DeviceRequestLine`), a workspace's or a box's (at the end of the chat,
/// `AgentListRow.proposal`) and one on Jamie's post in a tribe
/// (`TribeProposalCards`, decided from there). Amber
/// while it waits, as the approval card; the same keys as it
/// (`answerKeys`): Return accepts only a card read whole with nothing in
/// it that warns, Escape rejects. How it stands is PeelUI's
/// (`ProposalStance`, `ProposalCardState`), which the iPhone's card shares.
struct ProposalCardView: View {
    typealias Stance = ProposalStance
    typealias State = ProposalCardState

    let proposal: KeptProposal
    /// The workspace it is on, by name; nil for Peel's own strut.
    let org: String?
    let stance: Stance
    /// What the last read or decision said that the record does not.
    let note: String?
    /// The whole input, opened under the card when the fields do not cover it.
    let input: AgentDisclosure
    /// Accept or reject; nil once it is not yours to answer here.
    let answer: ((Bool) -> Void)?
    /// Everything under the title, opened by a click on it; nil where it
    /// always shows. A tribe's card starts shut: the post is someone else's.
    var details: AgentDisclosure?
    /// In a tribe, who answers it, for the line under a card that is not
    /// yours (`TribeDecider.line`).
    var decider = TribeDecider.owner
    /// Why it offers Reject alone: only an admin of its strut accepts it,
    /// and Peel decides it with the person's own token
    /// (`ProposalWatch.onlyAdminAccepts`). Nil offers both.
    var adminOnly: String?

    @Environment(\.listRowExpanding) private var expanding

    var body: some View {
        TimelineView(.redrawing(at: State.changesAt(proposal))) { context in
            card(at: context.date)
        }
    }

    private func card(at now: Date) -> some View {
        let shown = State(of: proposal, stance: stance, at: now)
        let card = proposal.record.shownCard
        let waiting = shown == .waiting
        let open = details?.isOpen ?? true
        // `Callout`'s box and tokens, drawn here: inside its baseline-aligned row a
        // long field, changed in place (the badge, the input opened), measured a line short.
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            header(card, shown: shown, open: open)
            if open {
                if let summary = card.summary {
                    Text(summary).muted().textSelection(.enabled)
                }
                if !card.fields.isEmpty {
                    Card(.inset) {
                        VStack(spacing: 0) {
                            ForEach(Array(card.fields.enumerated()), id: \.offset) { index, field in
                                if index > 0 { Theme.divider.frame(height: 1) }
                                ProposalFact(field: field)
                            }
                        }
                    }
                }
                if proposal.record.cardUnreadable {
                    Text("Peel can't read this card's details; what is shown comes from the input.")
                        .muted()
                        .foregroundStyle(Theme.attention)
                }
                if !card.full {
                    ProposalFullInput(record: proposal.record, disclosure: input)
                }
                if let rationale = proposal.record.rationale {
                    Text("The assistant's reason: \(rationale)").italic()
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let line = shown.outcomeLine(record: proposal.record, decider: decider) {
                    Text(line).muted().textSelection(.enabled)
                }
                if let note = note ?? (proposal.isAnswerStale(at: now) ? State.noAnswerYet : nil) {
                    Text(note).muted().foregroundStyle(Theme.attention)
                }
                if waiting, let answer {
                    HStack(spacing: Theme.Space.sm) {
                        if adminOnly == nil {
                            Button(card.accept) { answer(true) }
                                .buttonStyle(.peel(.primary, size: .sm))
                                .help(proposal.record.acceptsByKey ? String(localized: "Return") : String(localized: "Click to accept"))
                        }
                        Button(card.reject) { answer(false) }
                            .buttonStyle(.peel(adminOnly == nil ? .ghost : .outline, size: .sm))
                            .help("Escape")
                        Text(adminOnly ?? String(localized: "Nothing changes until you accept."))
                            .muted()
                            .padding(.leading, Theme.Space.xs)
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, 10)
        .background(waiting ? Theme.attention.opacity(0.07) : Theme.panel, in: shape)
        .overlay(shape.strokeBorder(waiting ? Theme.attention.opacity(0.28) : Theme.divider))
        .frame(maxWidth: MessageRow.textWidth, alignment: .leading)
        // Shut, it takes no key: what Return would accept is not on the screen.
        .answerKeys(enabled: waiting && answer != nil && open, returnAccepts: proposal.record.acceptsByKey && adminOnly == nil) {
            answer?(true)
        } reject: {
            answer?(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(waiting ? String(localized: "Waiting on you: \(card.title)") : String(localized: "\(card.title): \(shown.label?.lowercased() ?? "")"))
    }

    /// The title, where it is from and how it stands. With `details` a
    /// click on it opens or shuts the rest, and shut, one waiting on you says so.
    @ViewBuilder
    private func header(_ card: ProposalCard, shown: State, open: Bool) -> some View {
        let row = HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            if details != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.secondaryText)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .accessibilityHidden(true)
            }
            Image(systemName: "checklist")
                .font(.system(size: 13))
                .foregroundStyle(shown == .waiting ? Theme.attention : Theme.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                let title = Text(card.title)
                    .font(Theme.font(13, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                // A title that opens the card takes the click, not a selection.
                if details == nil { title.textSelection(.enabled) } else { title }
                Text([org.map { String(localized: "From \($0)") }, proposal.record.step].compactMap { $0 }.joined(separator: " · "))
                    .muted()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Theme.Space.sm)
            if !open, shown == .waiting {
                Text("Waiting on you").muted().foregroundStyle(Theme.attention)
            } else {
                ProposalStatus(shown: shown)
            }
        }
        if let details {
            Button {
                details.toggle(expanding: expanding)
            } label: {
                row.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? String(localized: "Hide the details") : String(localized: "Show the details"))
            .accessibilityValue(open ? String(localized: "Expanded") : String(localized: "Collapsed"))
        } else {
            row
        }
    }
}

/// One field of the card, as a `Fact` lays one out (its name in the
/// column, the value as `FactText`: code monospaced, a warning's icon and
/// tint) without `Fact`'s layout for an action at the end, which has none here.
private struct ProposalFact: View {
    let field: ProposalCard.Field

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            Text(field.label)
                .foregroundStyle(Theme.secondaryText)
                .frame(width: 110, alignment: .leading)
            FactText(text: field.shownValue, symbol: field.danger ? "exclamationmark.triangle.fill" : nil,
                     tint: field.danger ? Theme.destructive : nil, monospaced: field.kind == .code)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Theme.font(13))
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, 9)
        .frame(minHeight: 36)
    }
}

/// The badge at the card's top right: nothing while it waits on you, a
/// spinner with the word while strut is told or the step runs, then how it ended.
private struct ProposalStatus: View {
    let shown: ProposalCardView.State

    var body: some View {
        if let label = shown.label {
            if shown.isWorking {
                HStack(spacing: 6) {
                    PeelSpinner(size: 12, delayed: false)
                    Text(label).muted()
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
            } else {
                Badge(label, shown.badge)
            }
        }
    }
}

/// Under fields that leave part of the input out: that not everything is
/// shown, and the whole input on a click, as text; or that it is more than
/// Peel keeps of one, or that it never came (a tribe's post).
private struct ProposalFullInput: View {
    @Environment(\.listRowExpanding) private var expanding
    let record: ProposalRecord
    let disclosure: AgentDisclosure

    var body: some View {
        let text = record.inputText
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Not everything is shown.").muted()
                if text != nil {
                    Button(disclosure.isOpen ? String(localized: "Hide the full input") : String(localized: "Show the full input")) {
                        disclosure.toggle(expanding: expanding)
                    }
                    .buttonStyle(.peel(.link, size: .sm))
                } else if record.inputCut {
                    Text("The full input is larger than Peel keeps; strut has it.").muted()
                } else {
                    // A tribe's post carries the card alone.
                    Text("The rest wasn't sent with it.").muted()
                }
            }
            if disclosure.isOpen, let text {
                ScrollView(.horizontal) {
                    Text(text)
                        .font(Theme.code(11))
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: true)
                        .padding(Theme.Space.sm)
                }
                .frame(maxHeight: 320)
                .background(Theme.codeFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            }
        }
    }
}

/// A workspace's or a box's proposal at the end of the agent chat
/// (`AgentListRow.proposal`): its card as the watch hands it (`OrgCard`),
/// decided there with the person's token (`ProposalWatch.decide`).
struct OrgProposalRow: View {
    @Environment(AppModel.self) private var model
    let card: OrgCard
    let rowID: String

    var body: some View {
        let watch = model.proposals
        ProposalCardView(
            proposal: card.kept, org: card.org, stance: card.deciding.map { .deciding(accept: $0) } ?? .waiting, note: card.note,
            input: AgentDisclosures(rowID: rowID, rows: model.agentOpenRows).open("input"),
            answer: card.deciding != nil || card.kept.isOver ? nil : { accept in Task { await watch.decide(card.key, accept: accept) } },
            adminOnly: watch.onlyAdminAccepts(card.key)
        )
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// strut's proposals a member's (Jamie's) post in a tribe made, each as
/// its card under the post (`ChatRow.strutProposals`, docs/hive-tribes.md,
/// "Proposals in a tribe"), as the watch keeps it from the tribe's posts
/// (`AppModel.proposals`): a card only for a proposal whose post this is
/// (a later post claiming one draws none). Each starts shut to its title
/// and how it stands; a click on the title opens it, and reads a stub's
/// card from the workspace's strut when it has not been read
/// (`ProposalWatch.opened`); one that cannot be read here says it opens
/// for the workspace's members (`tribeNote`). Whose buttons they are is
/// `TribeDecider`'s: the person strut's record says the turn ran as, or
/// with no record read the tribe's owner (`isOwner`). They answer by a
/// reply to the post (`ProposalWatch.answerInTribe`); everyone else sees
/// the card, how it stands, and who decides it. A box's Jamie's post
/// (docs/box-proposals.md) is the same card, filled from that box when it
/// is linked here (else "<host> isn't linked here"), its buttons only for
/// the person strut's record names, and decided on the box.
struct TribeProposalCards: View {
    @Environment(AppModel.self) private var model
    let row: ChatRow
    let isOwner: Bool

    var body: some View {
        if let proposals = row.strutProposals {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                ForEach(proposals.proposed, id: \.id) { record in
                    card(ProposalKey(source: proposals.source, id: record.id))
                }
            }
            .agentNoteRow()
        }
    }

    @ViewBuilder
    private func card(_ key: ProposalKey) -> some View {
        let watch = model.proposals
        let disclosures = AgentDisclosures(rowID: row.id, rows: model.agentOpenRows)
        if let proposal = watch.kept[key], proposal.post?.uuid == row.message.uuid {
            let decider = watch.tribeDecider(key)
            let canAnswer = decider.answers(isOwner: isOwner)
            let stance: ProposalCardView.Stance = if let accept = watch.deciding[key] {
                .deciding(accept: accept)
            } else {
                canAnswer ? .waiting : .theirs
            }
            let details = disclosures.open("card-\(key.id)")
            ProposalCardView(
                proposal: proposal, org: watch.orgName(key.source), stance: stance, note: watch.tribeNote(key),
                input: disclosures.open("input-\(key.id)"),
                answer: canAnswer && !proposal.isOver
                    ? { accept in Task { await watch.answerInTribe(key, accept: accept, on: row.message) } } : nil,
                details: details, decider: decider, adminOnly: watch.onlyAdminAccepts(key)
            )
            .onChange(of: details.isOpen) { _, open in
                if open { watch.opened(key) }
            }
        }
    }
}

extension ProposalRecord {
    /// A first guess at its card's height, for a row not yet measured
    /// (`AgentListRow`): the header and the buttons or badge, a
    /// row per field, the summary and the reason when there are any.
    var estimatedCardHeight: CGFloat {
        let shown = shownCard
        return 110 + CGFloat(shown.fields.count) * 37 + (shown.summary == nil ? 0 : 50) + (rationale == nil ? 0 : 20)
    }

    /// The same for a card shut to its title (a tribe's, `ChatRow`).
    static let estimatedShutCardHeight: CGFloat = 56
}
