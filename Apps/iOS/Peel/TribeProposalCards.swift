import PeelCore
import PeelUI
import SwiftUI

/// strut's proposals a member's (Jamie's) post in a tribe made, each a card
/// under the post (`ChatRow.strutProposals`; docs/box-proposals.md, "Proposals
/// in a tribe", and docs/box-proposals.md), as the Mac's `TribeProposalCards`
/// keeps them in `AppModel.proposals`: a card only for a proposal whose post
/// this is. Each shows its title, where it is from and how it stands; a tap
/// opens it in a sheet (`ProposalSheet`), reading a stub's card from its
/// workspace or box first (`ProposalWatch.opened`).
struct TribeProposalCards: View {
    let row: ChatRow

    var body: some View {
        if let proposals = row.strutProposals {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                ForEach(proposals.proposed, id: \.id) { record in
                    TribeProposalCard(key: ProposalKey(source: proposals.source, id: record.id), message: row.message)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, RowMetrics.textInset)
            .padding(.trailing, Theme.phoneGutter)
            .padding(.vertical, 3)
        }
    }
}

/// One card, shut: its title, where it is from, and how it stands; amber
/// while it waits on you. A tap opens it.
private struct TribeProposalCard: View {
    @Environment(AppModel.self) private var model
    let key: ProposalKey
    let message: Message
    @State private var open = false

    var body: some View {
        if let standing = model.proposals.tribeCard(key, on: message.uuid, isOwner: model.tribes[message.chat]?.canManage == true) {
            TimelineView(.redrawing(at: ProposalCardState.changesAt(standing.proposal))) { context in
                let shown = ProposalCardState(of: standing.proposal, stance: standing.stance, at: context.date)
                Button {
                    open = true
                    model.proposals.opened(key)
                } label: {
                    card(standing.proposal, shown: shown)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the details")
            }
            .sheet(isPresented: $open) {
                SheetStack {
                    ProposalSheet(key: key, message: message)
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func card(_ proposal: KeptProposal, shown: ProposalCardState) -> some View {
        let waiting = shown == .waiting
        return HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "checklist")
                .foregroundStyle(waiting ? Theme.attention : Theme.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(proposal.record.shownCard.title)
                    .phoneFont(PhoneFont.row.weight(.semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                Text(ProposalWatch.origin(org: model.proposals.orgName(proposal.source), step: proposal.record.step))
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Theme.Space.sm)
            if waiting {
                Text("Waiting on you")
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.attention)
                    .fixedSize()
            } else {
                ProposalBadge(shown: shown)
            }
        }
        .frame(minHeight: Theme.touchTarget - 20)
        .calloutBox(attention: waiting)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// How a card stands, at its top right: a spinner with the word while it
/// is decided or the step runs, then how it ended.
private struct ProposalBadge: View {
    let shown: ProposalCardState

    var body: some View {
        if let label = shown.label {
            if shown.isWorking {
                HStack(spacing: 6) {
                    PeelSpinner(size: 12, delayed: false)
                    Text(label)
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
            } else {
                Badge(label, shown.badge)
            }
        }
    }
}

/// A card opened: what the person decides on (the summary, the fields, a
/// field that loses or lets loose something marked, the model's reason
/// apart), how it stands, and for the one who decides it the card's own
/// two buttons, a tap each: a workspace's answered by a reply to the post,
/// a box's on the box (`ProposalWatch.answerInTribe`). One only an admin
/// accepts offers Reject alone (`ProposalWatch.onlyAdminAccepts`).
private struct ProposalSheet: View {
    @Environment(AppModel.self) private var model
    let key: ProposalKey
    let message: Message

    @Environment(\.dismissSheet) private var dismiss

    var body: some View {
        let watch = model.proposals
        if let standing = watch.tribeCard(key, on: message.uuid, isOwner: model.tribes[message.chat]?.canManage == true) {
            let proposal = standing.proposal
            let card = proposal.record.shownCard
            TimelineView(.redrawing(at: ProposalCardState.changesAt(proposal))) { context in
                let shown = ProposalCardState(of: proposal, stance: standing.stance, at: context.date)
                let answers = shown == .waiting && standing.canAnswer && !proposal.isOver
                let adminOnly = watch.onlyAdminAccepts(key)
                SheetPage(title: String(localized: "Proposal")) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(card.title)
                                .phoneFont(.headline)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: Theme.Space.sm)
                            ProposalBadge(shown: shown)
                        }
                        Text(ProposalWatch.origin(org: watch.orgName(proposal.source), step: proposal.record.step))
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    if let summary = card.summary {
                        Text(summary)
                            .phoneFont(.row)
                            .foregroundStyle(Theme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !card.fields.isEmpty {
                        PhoneCard {
                            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                                ForEach(Array(card.fields.enumerated()), id: \.offset) { _, field in
                                    ProposalField(field: field)
                                }
                            }
                            .padding(Theme.Space.md)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if !card.full {
                        Text("Not everything is shown.")
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    if let rationale = proposal.record.rationale {
                        Text("The assistant's reason: \(rationale)")
                            .phoneFont(.secondary)
                            .italic()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let line = shown.outcomeLine(record: proposal.record, decider: standing.decider) {
                        Text(line)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                    }
                    if let note = watch.tribeNote(key) ?? (proposal.isAnswerStale(at: context.date) ? ProposalCardState.noAnswerYet : nil) {
                        Text(note)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.attention)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if answers, let adminOnly {
                        Text(adminOnly)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                    }
                } actions: {
                    if answers {
                        if adminOnly == nil {
                            Button { answer(true) } label: { Text(card.accept).frame(maxWidth: .infinity) }
                                .buttonStyle(.peel(.primary, size: .touch))
                        }
                        Button { answer(false) } label: { Text(card.reject).frame(maxWidth: .infinity) }
                            .buttonStyle(.peel(.outline, size: .touch))
                    }
                }
            }
        } else {
            // Gone meanwhile (Peel locked, the account closed): the sheet goes too.
            Color.clear.onAppear { dismiss() }
        }
    }

    private func answer(_ accept: Bool) {
        let watch = model.proposals
        Task { await watch.answerInTribe(key, accept: accept, on: message) }
    }

}

/// One field of the card as a fact (`FactRow`): its label over its value,
/// code monospaced, one that warns with its icon and tint.
private struct ProposalField: View {
    let field: ProposalCard.Field

    var body: some View {
        FactRow(field.label) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if field.danger {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .accessibilityLabel("Warning")
                }
                Text(field.shownValue)
                    .monospaced(field.kind == .code)
                    .textSelection(.enabled)
            }
            .foregroundStyle(field.danger ? Theme.destructive : Theme.text)
        }
    }
}
