import AgentKit
import PeelCore
import PeelUI
import SwiftUI

/// The assistant asks to look closer at one of the person's servers (`ServerLooks`,
/// docs/strut-run.md, "An hour of looking"): what it could see, for how long
/// and which model reads it. Allow asks for Touch ID, and like Approve has no
/// key of its own; Escape is no.
struct LookCard: View {
    @Environment(AppModel.self) private var model
    let looks: ServerLooks
    let question: ServerLooks.Question
    @State private var height: CGFloat = 0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
        let plan = question.plan
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Group {
                if plan.minutes % 60 == 0 {
                    Text("Let \(assistant) look at \(question.server) for \(plan.minutes / 60) hours?")
                } else {
                    Text("Let \(assistant) look at \(question.server) for \(plan.minutes) minutes?")
                }
            }
                .font(Theme.font(16, .semibold))
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                FactList(labelWidth: 110) {
                    row(String(localized: "Can see"), plan.looks.map(\.title).joined(separator: "\n"))
                    row(String(localized: "Can change"), String(localized: "Nothing"))
                    if let reader = question.reader { row(String(localized: "Read by"), reader) }
                    row(String(localized: "Answers"), String(localized: "Stay on \(question.server) for 30 days, for everyone let in to see"))
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .frame(maxHeight: height)
            .scrollBounceBehavior(.basedOnSize)
            if let problem = question.problem {
                Text(verbatim: problem)
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.Space.sm) {
                Button { looks.decline() } label: { Text("Don't allow").frame(maxWidth: .infinity) }
                    .buttonStyle(.peel(.outline))
                    .keyboardShortcut(.cancelAction)
                Button { looks.allow() } label: {
                    Text("Allow").buttonProgress(question.approving).frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.primary))
            }
            .disabled(question.approving)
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
        .padding(.vertical, 24)
        // Peel may be behind another app.
        .onAppear { if !Offscreen.isOn { NSApp.requestUserAttention(.informationalRequest) } }
    }

    private var assistant: String { model.agent?.name ?? AgentSession.defaultName }

    private func row(_ label: String, _ value: String) -> some View {
        Fact(label) {
            Text(verbatim: value).fixedSize(horizontal: false, vertical: true)
        } trailing: { EmptyView() }
    }
}

/// While a server's hour lasts, on every page: how long is left, and Stop.
struct LookHourBar: View {
    @Environment(AppModel.self) private var model
    let looks: ServerLooks
    let hour: LookHour

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            // The timeline's own date is the minute's start, up to a minute ago.
            TimelineView(.periodic(from: hour.until, by: 60)) { now in
                Text("\(assistant) can look at \(looks.name) · \(Self.left(until: hour.until, at: max(now.date, Date())))")
            }
            Button("Stop") { looks.stop() }
                .buttonStyle(.peel(.outline))
        }
        .font(Theme.font(12))
        .foregroundStyle(Theme.secondaryText)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Theme.panel)
        .overlay(alignment: .top) { Theme.divider.frame(height: 1) }
    }

    private var assistant: String { model.agent?.name ?? AgentSession.defaultName }

    /// Rounded up, so it never says 0 while it still may.
    static func left(until: Date, at now: Date) -> String {
        let minutes = max(1, Int((until.timeIntervalSince(now) / 60).rounded(.up)))
        return minutes > 60 ? String(localized: "\(minutes / 60) h \(minutes % 60) min left") : String(localized: "\(minutes) min left")
    }
}
