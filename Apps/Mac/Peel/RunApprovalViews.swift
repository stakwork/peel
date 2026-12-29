import PeelCore
import PeelUI
import SwiftUI

/// A server's request on screen (`RunApprovals.stage`, docs/strut-run.md),
/// centered over the main window: the server, the action, every value and
/// when it runs out, all from what will be signed; Approve asks for Touch ID.
/// Approve has no key of its own, so a Return meant for something else
/// approves nothing; Escape declines.
struct RunApprovalCard: View {
    @Environment(AppModel.self) private var model
    let stage: RunApprovals.Stage

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            switch stage {
            case .reading:
                HStack(spacing: Theme.Space.sm) {
                    ProgressView().controlSize(.small)
                    Text("Reading the request…")
                }
                button(String(localized: "Cancel"), .outline)
            case .asking(let review, _), .approving(let review):
                // One view for both, so what was read stays read after a cancelled Touch ID.
                RunApprovalRequest(review: review, problem: problem, approving: stage == .approving(review))
            case .unsent(let review, _, let problem):
                heading(String(localized: "Approved, but not sent"))
                Text(review.title)
                Text(problem).foregroundStyle(Theme.attention)
                HStack(spacing: Theme.Space.sm) {
                    button(String(localized: "Close"), .outline)
                    Button { model.runApprovals.sendAgain() } label: { Text("Send again").frame(maxWidth: .infinity) }
                        .buttonStyle(.peel(.primary))
                }
            case .sent(let review):
                heading(String(localized: "Approved"))
                Text("Sent to \(review.shownServer).")
                button(String(localized: "Done"), .primary)
            case .refused(let why):
                heading(String(localized: "Can't approve this"))
                Text(why)
                button(String(localized: "Close"), .outline)
            }
        }
        .font(Theme.font(13))
        .padding(24)
        .frame(width: 460)
        .background {
            shape
                .fill(Theme.sidebar)
                .shadow(color: Theme.popoverShadow, radius: 10, y: 4)
        }
        .overlay(shape.strokeBorder(Theme.formEdge))
        .accessibilityElement(children: .contain)
        // Never taller than the window: a request scrolls inside it.
        .padding(.vertical, 24)
        // The assistant asked for it, and Peel may be behind another app.
        .onAppear { if model.runApprovals.isAssistants, !Offscreen.isOn { NSApp.requestUserAttention(.informationalRequest) } }
    }

    private var problem: String? { if case .asking(_, let problem) = stage { problem } else { nil } }

    private func heading(_ text: String) -> some View {
        Text(verbatim: text)
            .font(Theme.font(16, .semibold))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button(_ title: String, _ variant: PeelButton.Variant) -> some View {
        Button { model.runApprovals.dismiss() } label: { Text(verbatim: title).frame(maxWidth: .infinity) }
            .buttonStyle(.peel(variant))
            .keyboardShortcut(.cancelAction)
    }
}

/// The request itself, all of it in one scroll with Decline and Approve
/// under it. Approve waits until the end has been on screen, so no value,
/// however long, can push another out of sight unseen.
private struct RunApprovalRequest: View {
    @Environment(AppModel.self) private var model
    let review: RunReview
    let problem: String?
    let approving: Bool
    @State private var height: CGFloat = 0
    @State private var readAll = false
    @State private var ranOut = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text(verbatim: review.title)
                    .font(Theme.font(16, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                facts
                // The author's own names for things, apart from Peel's.
                if !review.values.isEmpty {
                    FactList(labelWidth: 110) { ForEach(review.values) { row($0.label, $0.text) } }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(maxHeight: height)
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: Bool.self) {
            $0.contentSize.height > 0 && $0.visibleRect.maxY >= $0.contentSize.height - 1
        } action: { _, atEnd in
            if atEnd { readAll = true }
        }
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if let problem = ranOut && !approving ? model.runApprovals.ranOut(review.link).description : problem {
                Text(verbatim: problem)
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !readAll {
                Text("Scroll down to read all of it.").muted()
            }
            HStack(spacing: Theme.Space.sm) {
                Button { model.runApprovals.decline() } label: { Text("Decline").frame(maxWidth: .infinity) }
                    .buttonStyle(.peel(.outline))
                    .keyboardShortcut(.cancelAction)
                Button { model.runApprovals.approve() } label: {
                    Text("Approve").buttonProgress(approving).frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.primary))
                .disabled(ranOut || !readAll)
            }
            .disabled(approving)
        }
        .task {
            while review.canApprove() {
                guard (try? await Task.sleep(for: .seconds(max(1, review.expires.timeIntervalSinceNow - RunReview.margin)))) != nil else { return }
            }
            ranOut = true
        }
    }

    /// What Peel itself says of the request.
    private var facts: some View {
        FactList(labelWidth: 110) {
            if model.runApprovals.isAssistants, let name = model.agent?.name { row(String(localized: "Asked by"), name) }
            row(String(localized: "Server"), review.shownServer)
            if !review.effects.isEmpty { row(String(localized: "What it does"), review.effects.joined(separator: "\n")) }
            if let payment = review.payment {
                Fact(String(localized: "Amount")) {
                    Text(Sats.exact(msat: payment.amountMsat)).font(Theme.font(15, .semibold))
                } trailing: { EmptyView() }
                row(String(localized: "Pays"), payment.payee)
            }
            row(String(localized: "Written by"), review.signer)
            row(String(localized: "Expires"), review.expires.formatted(date: .omitted, time: .shortened))
        }
    }

    /// The value whole, whatever its length: never cut short with "…".
    private func row(_ label: String, _ value: String) -> some View {
        Fact(label) {
            Text(verbatim: value)
                .fontDesign(value.count > 32 && !value.contains(" ") ? .monospaced : nil)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } trailing: { EmptyView() }
    }
}
