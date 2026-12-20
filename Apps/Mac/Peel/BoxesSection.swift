import AgentKit
import PeelAgent
import PeelCore
import PeelUI
import SwiftUI

/// A box's link waiting for the person's yes (`Boxes.asking`), centered over
/// the main window: "Do you want to link your Peel account to \"<host>\"?",
/// Link or Cancel. Nothing is signed without the click.
struct BoxLinkConfirm: View {
    @Environment(AppModel.self) private var model
    let offer: BoxLinkOffer

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            HStack(alignment: .top, spacing: Theme.Space.sm) {
                Text(BoxWords.title(offer))
                    .font(Theme.font(16, .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.Space.xs)
                IconButton("xmark", help: String(localized: "Close")) { model.boxes.decline() }
                    .padding(.top, -4)
                    .padding(.trailing, -6)
            }
            VStack(spacing: Theme.Space.sm) {
                Button {
                    model.boxes.accept()
                    model.openAccount(.connections)
                } label: {
                    Text("Link").frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.primary))
                Button {
                    model.boxes.decline()
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.outline))
                .keyboardShortcut(.cancelAction)
            }
            .padding(.top, Theme.Space.sm)
        }
        .padding(24)
        .frame(width: 320)
        .background {
            shape
                .fill(Theme.sidebar)
                .shadow(color: Theme.popoverShadow, radius: 10, y: 4)
        }
        .overlay(shape.strokeBorder(Theme.formEdge))
        .accessibilityElement(children: .contain)
    }
}

/// Account › Connections › Boxes (`AppModel.boxes`): the strut boxes this
/// account is linked to, each as its member, with Talk to Jamie when its
/// Jamie takes calls (docs/box-talk.md), Open (the box's own strut UI in
/// the web pane, as them, where its apps are) and Forget; a link under
/// way, and what went wrong or was let go. A box is linked from its own
/// Connect, by its QR code or Open in Peel.
struct BoxesSection: View {
    @Environment(AppModel.self) private var model
    @State private var alertPrefsByHost: [String: PerServerAlertPreferences] = [:]
    @State private var eventSummaries: [String: ServerEventCounts] = [:]
    @State private var alertsSheetBox: BoxLink?
    @State private var showingGlobalAlerts = false

    var body: some View {
        let boxes = model.boxes
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(String(localized: "Stadeum servers")) {
                if let offer = boxes.linking {
                    Fact(offer.host) {
                        Text("Linking Peel…").muted()
                    } trailing: {
                        ProgressView().controlSize(.small)
                    }
                }
                // Those the agent can ask: on strut as peers (docs/box-agent-peer.md).
                let askable = model.agent == nil ? [] : Set(model.serverPeers.map(\.url))
                ForEach(boxes.links) { box in
                    let normalizedOrigin = InboxEnvelope.normalizeOrigin(box.url.absoluteString)
                    let hostID = ServerAlertPreferenceItem.serverIdentifier(for: box.host)
                    let statusLine = ServerAlertSummary.statusLine(
                        prefs: alertPrefsByHost[hostID] ?? .default,
                        counts: eventSummaries[normalizedOrigin] ?? .zero
                    )
                    BoxRow(
                        box: box,
                        askable: askable.contains(box.url),
                        alertSummary: statusLine,
                        onOpenAlerts: { alertsSheetBox = box }
                    )
                }
                if !boxes.links.isEmpty {
                    Fact(String(localized: "Server Alerts")) {
                        Text(String(localized: "Global rules, synced delivery defaults, quiet hours, and all saved events")).muted()
                    } trailing: {
                        Button(String(localized: "Manage")) { showingGlobalAlerts = true }
                            .buttonStyle(.peel(.outline))
                    }
                }
                if boxes.links.isEmpty, boxes.linking == nil {
                    Fact(String(localized: "Stadeum servers")) {
                        Text(BoxWords.howToLink).muted().fixedSize(horizontal: false, vertical: true)
                    } trailing: {
                        EmptyView()
                    }
                }
                if let home = model.talk.developmentHome {
                    Fact(home.name) {
                        Text("Development home, \(home.url.absoluteString)").muted()
                    } trailing: {
                        TalkButton(home: home)
                    }
                }
            }
            ForEach([boxes.notice, boxes.problem].compactMap { $0 }, id: \.self) { line in
                Text(line)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        // Which boxes take a Talk call, unless read in the last minute.
        .task(id: boxes.links.map(\.url)) {
            await model.readCallBoxes()
            await reloadAlertSummaries()
        }
        .sheet(item: $alertsSheetBox) { box in
            ServerAlertsSheet(
                box: box,
                onOpenGlobal: { showingGlobalAlerts = true },
                onChanged: { Task { await reloadAlertSummaries() } }
            )
            .environment(model)
        }
        .sheet(isPresented: $showingGlobalAlerts) {
            GlobalServerAlertsSheet {
                Task { await reloadAlertSummaries() }
            }
            .environment(model)
        }
    }

    private func reloadAlertSummaries() async {
        eventSummaries = await model.serverEventSummaries()
        var loaded: [String: PerServerAlertPreferences] = [:]
        for box in model.boxes.links {
            let hostID = ServerAlertPreferenceItem.serverIdentifier(for: box.host)
            loaded[hostID] = await model.serverAlertPreferences(forHost: box.host)
        }
        alertPrefsByHost = loaded
    }
}

/// One linked box: its name, who Peel is there and, under it, its whole
/// address (the one place a person reads it); whether the agent asks
/// before handing it a request (docs/box-agent-peer.md); its alert status
/// summary; Alerts, Talk to Jamie, Open and Forget.
private struct BoxRow: View {
    @Environment(AppModel.self) private var model
    let box: BoxLink
    /// Whether the agent can ask its Jamie.
    let askable: Bool
    let alertSummary: String
    let onOpenAlerts: () -> Void
    @State private var opening = false
    @State private var forgetting = false

    var body: some View {
        let rule = askable ? model.peerRule(DeviceActions.serverRuleTarget(box)) : nil
        Fact(box.title) {
            VStack(alignment: .leading, spacing: 2) {
                Text("As \(box.person)")
                Text(verbatim: box.host)
                Text(verbatim: alertSummary)
                if askable { AskingLine(rule: rule) }
            }
            .muted()
        } trailing: {
            HStack(spacing: Theme.Space.sm) {
                if let rule, !forgetting {
                    AskFirstButton(rule: rule, name: box.title) { model.boxes.problem = $0 }
                }
                if !forgetting {
                    Button(String(localized: "Alerts")) { onOpenAlerts() }
                        .buttonStyle(.peel(.outline))
                }
                if !forgetting, let home = model.boxes.talkHome(of: box) {
                    TalkButton(home: home)
                }
                if !forgetting {
                    Button { open() } label: { Text("Open").buttonProgress(opening) }
                        .buttonStyle(.peel(.outline))
                        .disabled(opening)
                }
                InlineConfirm(trigger: String(localized: "Forget"), prompt: String(localized: "Forget \(box.title)?"),
                              explanation: String(localized: "Peel stops opening it as \(box.person). The server keeps the link until you remove it in Connect there."),
                              confirm: String(localized: "Forget"), alignment: .trailing, confirming: $forgetting) {
                    model.boxes.forget(box)
                }
            }
        }
    }

    private func open() {
        opening = true
        Task {
            defer { opening = false }
            if let page = await model.boxes.page(of: box) { model.web.open(box: page) }
        }
    }
}

/// Whether the agent asks before handing a linked server's Jamie a request:
/// "Always allow" on its card, kept as `rule`, makes it send unasked.
struct AskingLine: View {
    let rule: ApprovalRule?

    var body: some View {
        Text(rule == nil ? String(localized: "Asks you before each request") : String(localized: "Sends without asking"))
    }
}

/// Ask first: takes back the "Always allow" for one linked server (`name`);
/// why it could not goes to `problem`.
struct AskFirstButton: View {
    @Environment(AppModel.self) private var model
    let rule: ApprovalRule
    let name: String
    let problem: (String) -> Void

    var body: some View {
        Button("Ask first") {
            do {
                try model.agent?.revoke(rule)
            } catch {
                problem(PeelError.problem(error, couldNot: String(localized: "change how \(name) is asked")))
            }
        }
        .buttonStyle(.peel(.outline))
    }
}
