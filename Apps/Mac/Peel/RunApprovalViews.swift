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
                Text("Sent to \(review.server).")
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
            if let problem = ranOut && !approving ? RunProblem.ranOut.description : problem {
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
            row(String(localized: "Server"), review.server)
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

/// Account › Approvals: this Mac's approval key, for whoever runs a server
/// to give a permission to, and the servers set up here.
struct RunApprovalsSection: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false

    private func leave() {
        adding = false
        model.runApprovals.clearProblem()
    }

    var body: some View {
        let approvals = model.runApprovals
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(String(localized: "Your approval key")) {
                Fact(String(localized: "Key")) {
                    if let key = approvals.publicKey {
                        Text(verbatim: key.hex)
                            .fontDesign(.monospaced)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Stays on this Mac and asks for Touch ID each time.").muted()
                    }
                } trailing: {
                    if let key = approvals.publicKey {
                        CopyButton(String(localized: "Copy"), text: key.hex).buttonStyle(.peel(.outline))
                    } else {
                        Button("Create") { approvals.makeKey() }.buttonStyle(.peel(.outline))
                    }
                }
            }
            SettingsSection(String(localized: "Servers you approve for")) {
                // The server set up from this Mac: looked after in Connections.
                if let mine = approvals.ownPermission {
                    Fact(mine.servers.formatted(.list(type: .and))) {
                        Text(RunStoreRow.words(mine)).muted()
                    } trailing: { EmptyView() }
                }
                ForEach(approvals.stores) { RunStoreRow(store: $0) }
                if adding {
                    PasteForm(label: String(localized: "Server setup"), helper: String(localized: "From whoever runs the server"),
                              done: leave) { approvals.add(setup: $0) }
                } else {
                    Fact(String(localized: "Add a server")) { Spacer(minLength: 0) } trailing: {
                        Button("Add") { adding = true }.buttonStyle(.peel(.outline))
                    }
                }
            }
            if let problem = approvals.problem {
                Text(verbatim: problem)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }
}

/// One store: whose it is, what this Mac may approve there, Add permission and Remove.
private struct RunStoreRow: View {
    @Environment(AppModel.self) private var model
    let store: RunStore
    @State private var adding = false
    @State private var removing = false

    private func leave() {
        adding = false
        model.runApprovals.clearProblem()
    }

    var body: some View {
        if adding {
            PasteForm(label: String(localized: "Your permission"), helper: String(localized: "Made for your approval key"),
                      done: leave) { model.runApprovals.add(permission: $0, to: store) }
        } else {
            Fact(store.host) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: store.organization)
                    permission
                }
                .muted()
            } trailing: {
                HStack(spacing: Theme.Space.sm) {
                    if !removing {
                        Button(store.permission == nil ? String(localized: "Add permission") : String(localized: "Replace")) { adding = true }
                            .buttonStyle(.peel(.outline))
                            .disabled(model.runApprovals.publicKey == nil)
                    }
                    InlineConfirm(trigger: String(localized: "Remove"), prompt: String(localized: "Remove \(store.host)?"),
                                  confirm: String(localized: "Remove"), alignment: .trailing, confirming: $removing) {
                        model.runApprovals.remove(store)
                    }
                }
            }
        }
    }

    @ViewBuilder private var permission: some View {
        if let permission = store.permission {
            Text(Self.words(permission))
        } else {
            Text("No permission yet")
        }
    }

    static func words(_ permission: RunStore.Permission) -> String {
        let servers = permission.servers.formatted(.list(type: .and))
        let day = permission.expires.formatted(date: .abbreviated, time: .omitted)
        if permission.expires <= .now { return String(localized: "Permission ran out \(day)") }
        return permission.approves ? String(localized: "Approves for \(servers) until \(day)") : String(localized: "Only looks at \(servers) until \(day)")
    }
}

/// Something given to the person as text, pasted whole.
private struct PasteForm: View {
    let label: String
    let helper: String
    let done: () -> Void
    /// Keeps it; false when it could not, which the section says.
    let add: (String) -> Bool
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormItem(label: label, helper: helper) {
                FormTextField(label: label, prompt: String(localized: "Paste it here"), text: $text, axis: .vertical,
                              monospaced: true, focusOnAppear: true)
            }
            FormFooter(problem: nil) {
                Button("Cancel", action: done).buttonStyle(.peel(.outline))
                Button("Add") { if add(text) { done() } }
                    .buttonStyle(.peel(.primary))
                    .disabled(text.trimmed.isEmpty)
            }
        }
        .padding(settingsRowPadding)
    }
}
