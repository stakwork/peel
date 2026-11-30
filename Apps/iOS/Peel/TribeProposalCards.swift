import PeelCore
import PeelUI
import SwiftUI

/// strut's proposals a member's (Jamie's) post in a tribe made, each a card
/// under the post (`ChatRow.strutProposals`; docs/hive-tribes.md, "Proposals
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

/// How a card on a tribe's post stands for this reader: whose buttons they
/// are (`TribeDecider`: the person strut's record names, or with none read
/// a workspace's tribe's owner; on a box, only the person it names) and
/// whether it is being decided. The card and its sheet read it alike.
private struct TribeCardStanding {
    let proposal: KeptProposal
    let decider: TribeDecider
    let stance: ProposalStance
    let canAnswer: Bool

    @MainActor init?(_ key: ProposalKey, on message: Message, in model: AppModel) {
        let watch = model.proposals
        guard let proposal = watch.kept[key], proposal.post?.uuid == message.uuid else { return nil }
        self.proposal = proposal
        decider = watch.tribeDecider(key)
        canAnswer = decider.answers(isOwner: model.tribes[message.chat]?.canManage == true)
        stance = watch.deciding[key].map { .deciding(accept: $0) } ?? (canAnswer ? .waiting : .theirs)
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
        if let standing = TribeCardStanding(key, on: message, in: model) {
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
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "checklist")
                .foregroundStyle(waiting ? Theme.attention : Theme.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(proposal.record.shownCard.title)
                    .phoneFont(PhoneFont.row.weight(.semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                Text(ProposalSheet.origin(of: proposal, in: model.proposals))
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
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, 10)
        .frame(minHeight: Theme.touchTarget)
        .background(waiting ? Theme.attention.opacity(0.07) : Theme.panel, in: shape)
        .overlay(shape.strokeBorder(waiting ? Theme.attention.opacity(0.28) : Theme.divider))
        .contentShape(shape)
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
        if let standing = TribeCardStanding(key, on: message, in: model) {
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
                        Text(Self.origin(of: proposal, in: watch))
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

    /// Where it is from and its step: "From peel · app/grant".
    static func origin(of proposal: KeptProposal, in watch: ProposalWatch) -> String {
        ProposalWatch.origin(org: watch.orgName(proposal.source), step: proposal.record.step)
    }
}

/// One field of the card: its label over its value, code monospaced, one
/// that warns with its icon and tint.
private struct ProposalField: View {
    let field: ProposalCard.Field

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(field.label)
                .phoneFont(.secondary)
                .foregroundStyle(Theme.quietText(on: .raised))
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if field.danger {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.destructive)
                        .accessibilityLabel("Warning")
                }
                Text(field.shownValue)
                    .phoneFont(.row)
                    .monospaced(field.kind == .code)
                    .foregroundStyle(field.danger ? Theme.destructive : Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
