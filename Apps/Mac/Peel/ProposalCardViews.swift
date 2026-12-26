import PeelCore
import PeelUI
import SwiftUI

/// A local strut proposal's card in the agent chat (`ProposalRecord`,
/// docs/agent-on-strut.md, "Built: proposal cards"), rendered inline on its
/// request's line (`DeviceRequestLine`): `Callout`'s box with the title,
/// step, summary, the facts the person decides on (`Fact`'s rows on the chat's
/// inset card; a field with `danger` tinted as a loss, the one red), the
/// model's reason apart, and either the card's own two buttons or how it
/// ended, as a badge at the top right. Amber while it waits, as the approval
/// card; the same keys as it (`answerKeys`): Return accepts only a card read
/// whole with nothing in it that warns, Escape rejects.
struct ProposalCardView: View {
    let proposal: KeptProposal
    let stance: ProposalStance
    /// What the last read said that the record does not.
    let note: String?
    /// The whole input, opened under the card when the fields do not cover it.
    let input: AgentDisclosure
    /// Accept or reject; nil once it is not yours to answer here.
    let answer: ((Bool) -> Void)?

    var body: some View {
        TimelineView(.redrawing(at: ProposalCardState.changesAt(proposal))) { context in
            card(at: context.date)
        }
    }

    private func card(at now: Date) -> some View {
        let shown = ProposalCardState(of: proposal, stance: stance, at: now)
        let card = proposal.record.shownCard
        let waiting = shown == .waiting
        // `Callout`'s box (`calloutBox`), not `Callout` itself: inside its baseline-aligned
        // row a long field, changed in place (the badge, the input opened), measured a line short.
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            header(card, shown: shown)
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
            if let line = shown.outcomeLine(record: proposal.record) {
                Text(line).muted().textSelection(.enabled)
            }
            if let note {
                Text(note).muted().foregroundStyle(Theme.attention)
            }
            if waiting, let answer {
                HStack(spacing: Theme.Space.sm) {
                    Button(card.accept) { answer(true) }
                        .buttonStyle(.peel(.primary, size: .sm))
                        .help(proposal.record.acceptsByKey ? String(localized: "Return") : String(localized: "Click to accept"))
                    Button(card.reject) { answer(false) }
                        .buttonStyle(.peel(.ghost, size: .sm))
                        .help("Escape")
                    Text("Nothing changes until you accept.")
                        .muted()
                        .padding(.leading, Theme.Space.xs)
                }
                .padding(.top, 2)
            }
        }
        .calloutBox(attention: waiting)
        .frame(maxWidth: MessageRow.textWidth, alignment: .leading)
        .answerKeys(enabled: waiting && answer != nil, returnAccepts: proposal.record.acceptsByKey) {
            answer?(true)
        } reject: {
            answer?(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(waiting ? String(localized: "Waiting on you: \(card.title)") : String(localized: "\(card.title): \(shown.label?.lowercased() ?? "")"))
    }

    /// The title, step, and how it stands.
    private func header(_ card: ProposalCard, shown: ProposalCardState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
            Image(systemName: "checklist")
                .font(.system(size: 13))
                .foregroundStyle(shown == .waiting ? Theme.attention : Theme.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(Theme.font(13, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(proposal.record.step)
                    .muted()
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: Theme.Space.sm)
            ProposalStatus(shown: shown)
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
    let shown: ProposalCardState

    var body: some View {
        if let label = shown.label {
            if shown.isWorking {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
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
/// Peel keeps of one.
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
