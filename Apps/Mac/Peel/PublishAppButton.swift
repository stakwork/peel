import PeelAgent
import PeelCore
import PeelUI
import SwiftUI

/// Publish, on one of the person's own apps (docs/box-apps.md): to a linked
/// Stadeum server, for everyone there. On one that is there already, Publish
/// changes, while there are any.
struct PublishAppButton: View {
    @Environment(AppModel.self) private var model
    let app: WorkspaceApp
    /// How often its page was made again: read again with it.
    let loads: Int
    /// What publishing would do, for an app that may be there already.
    @State private var known: AppPublishPlan?

    private struct ReadID: Hashable {
        let app: WorkspaceApp
        let loads: Int
        let servers: [URL]
    }

    var body: some View {
        let servers = model.publishServers(app)
        let publishing = model.publishing
        let shown = publishing.app?.id == app.id
        Group {
            if let first = servers.first, app.package == nil || known?.state == .new || known?.state == .changed || shown {
                Button { Task { await model.readPublish(app, to: first) } } label: {
                    Text(known?.state == .changed ? String(localized: "Publish changes") : String(localized: "Publish"))
                }
                .buttonStyle(.peel(.outline, size: .sm))
                .disabled(publishing.working)
                .peelPopover(isPresented: Binding(get: { shown }, set: { if !$0, !publishing.working { publishing.close() } }), edge: .trailing) {
                    PublishAppPanel(app: app, servers: servers)
                }
            } else if known?.state == .waiting {
                Text("Waiting for an admin").muted()
            }
        }
        .task(id: ReadID(app: app, loads: loads, servers: servers.map(\.url))) {
            known = app.package == nil ? nil : await model.publishPlan(app)
        }
    }
}

/// Where it goes and what happens there. Then Publish.
struct PublishAppPanel: View {
    @Environment(AppModel.self) private var model
    let app: WorkspaceApp
    let servers: [BoxLink]

    var body: some View {
        let publishing = model.publishing
        let plan = publishing.plan
        let server = publishing.link?.title ?? ""
        Panel(title(plan, server), close: publishing.close) {
            VStack(alignment: .leading, spacing: 12) {
                if servers.count > 1, let link = publishing.link {
                    SegmentedChoice(selection: Binding(get: { link.url }, set: { url in
                        guard let link = servers.first(where: { $0.url == url }) else { return }
                        Task { await model.readPublish(app, to: link) }
                    }), options: servers.map { ($0.url, $0.title) })
                    .disabled(publishing.working)
                }
                if let refusal = plan?.refusal {
                    ProblemText(refusal)
                } else if let plan {
                    ForEach(lines(plan, server), id: \.self) { Text(verbatim: $0).fixedSize(horizontal: false, vertical: true) }
                } else if publishing.problem == nil {
                    Text("Loading…").muted()
                }
                if let problem = publishing.problem { ProblemText(problem) }
            }
        } footer: {
            FormFooter(problem: nil) {
                Button(takes(plan) ? String(localized: "Cancel") : String(localized: "Close"), action: publishing.close)
                    .buttonStyle(.peel(.outline, size: .sm)).disabled(publishing.working)
                if takes(plan) {
                    Button { Task { await model.publishApp() } } label: { Text("Publish").buttonProgress(publishing.working) }
                        .buttonStyle(.peel(.primary, size: .sm))
                        .disabled(publishing.working)
                }
            }
        }
    }

    private func title(_ plan: AppPublishPlan?, _ server: String) -> String {
        plan?.state == .changed ? String(localized: "Publish changes to \(app.title)?") : String(localized: "Publish \(app.title) to \(server)?")
    }

    private func takes(_ plan: AppPublishPlan?) -> Bool {
        plan.map { $0.refusal == nil && ($0.state == .new || $0.state == .changed) } ?? false
    }

    private func lines(_ plan: AppPublishPlan, _ server: String) -> [String] {
        switch plan.state {
        case .same: return [String(localized: "\(server) has this version.")]
        case .waiting: return [String(localized: "An admin of \(server) accepts it first.")]
        case .new, .changed: break
        }
        var lines = [plan.isLive ? String(localized: "Everyone on \(server) can use it right away.")
            : String(localized: "Everyone on \(server) can use it once an admin there accepts it.")]
        if plan.isAnother { lines.append(String(localized: "\(server) already has an app called \(app.title). This adds another.")) }
        if plan.startsEmpty {
            lines.append(String(localized: "What people save in it is shared, and starts empty. What you saved before isn't sent."))
        } else if plan.state == .new {
            lines.append(String(localized: "What you saved in it stays on this Mac."))
        }
        return lines
    }
}
