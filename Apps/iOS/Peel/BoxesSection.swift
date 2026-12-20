import PeelCore
import PeelUI
import SwiftUI

/// You › Stadeum servers (`AppModel.boxes`): the Stadeum servers this account
/// is linked to, each as its member. A tap opens the server's own strut UI as
/// them, where its apps are (`Boxes.page(of:)`); a swipe or a long press
/// forgets it here. Always shown, with linking instructions when empty.
struct BoxesSection: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    /// The box whose page is being opened.
    @State private var opening: URL?
    @State private var alertPrefsByHost: [String: PerServerAlertPreferences] = [:]
    @State private var eventSummaries: [String: ServerEventCounts] = [:]
    @State private var alertsSheetBox: BoxLink?
    @State private var showingGlobalAlerts = false

    var body: some View {
        let boxes = model.boxes
        Section {
            ForEach(boxes.links) { box in
                let normalizedOrigin = InboxEnvelope.normalizeOrigin(box.url.absoluteString)
                let hostID = ServerAlertPreferenceItem.serverIdentifier(for: box.host)
                let statusLine = ServerAlertSummary.statusLine(
                    prefs: alertPrefsByHost[hostID] ?? .default,
                    counts: eventSummaries[normalizedOrigin] ?? .zero
                )
                HStack(spacing: Theme.Space.sm) {
                    Button { open(box) } label: {
                        HStack {
                            // Its name, whole address, and one-line alert status summary under it.
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: box.title)
                                Text(verbatim: box.host)
                                    .phoneFont(.secondary)
                                    .foregroundStyle(Theme.quietText(on: .raised))
                                Text(verbatim: statusLine)
                                    .phoneFont(.secondary)
                                    .foregroundStyle(Theme.quietText(on: .raised))
                            }
                            Spacer()
                            if opening == box.url {
                                ProgressView()
                            } else {
                                Text(verbatim: box.person)
                                    .foregroundStyle(Theme.quietText(on: .raised))
                            }
                        }
                    }
                    .disabled(opening != nil)
                    .accessibilityHint("Opens \(box.title) as \(box.person)")

                    Button(String(localized: "Alerts")) {
                        alertsSheetBox = box
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .swipeActions {
                    Button("Forget", role: .destructive) { boxes.forget(box) }
                    Button(String(localized: "Alerts")) { alertsSheetBox = box }
                }
                .contextMenu {
                    Button(String(localized: "Alerts"), systemImage: "bell") { alertsSheetBox = box }
                    Button("Forget", systemImage: "trash", role: .destructive) { boxes.forget(box) }
                }
            }
            if !boxes.links.isEmpty {
                Button { showingGlobalAlerts = true } label: {
                    LabeledContent(String(localized: "Server Alerts")) {
                        Text(String(localized: "Rules & Audit Log"))
                    }
                }
            }
            if let offer = boxes.linking {
                HStack(spacing: Theme.Space.sm) {
                    ProgressView()
                    Text("Linking Peel to \(offer.host)…")
                        .foregroundStyle(Theme.quietText(on: .raised))
                }
            }
            if boxes.links.isEmpty, boxes.linking == nil {
                Text(BoxWords.howToLink)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.quietText(on: .raised))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach([boxes.notice, boxes.problem].compactMap { $0 }, id: \.self) { line in
                Text(line)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            PhoneSectionHeader(String(localized: "Stadeum servers"))
        } footer: {
            if !boxes.links.isEmpty {
                Text(BoxWords.howToLink)
            }
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)
        .task(id: boxes.links.map(\.url)) {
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

    private func open(_ box: BoxLink) {
        opening = box.url
        Task {
            defer { opening = nil }
            if let page = await model.boxes.page(of: box) { router.orgPage = page }
        }
    }
}
