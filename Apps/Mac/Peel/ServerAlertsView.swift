import PeelCore
import PeelUI
import SwiftUI

/// Display labels for server alert delivery methods and modes shared by Mac views.
extension ServerAlertDeliveryMethod {
    var displayName: String {
        switch self {
        case .silent: String(localized: "Silent")
        case .badge: String(localized: "Badge")
        case .banner: String(localized: "Banner")
        case .sound: String(localized: "Sound")
        case .urgent: String(localized: "Urgent")
        case .voice: String(localized: "Voice readout")
        case .call: String(localized: "Call ring")
        }
    }
}

extension ServerAlertMode {
    var displayName: String {
        switch self {
        case .agent: String(localized: "Filtered by your agent")
        case .all: String(localized: "All alerts")
        case .muted: String(localized: "Muted")
        }
    }
}

extension ServerEventVerdict {
    var displayName: String {
        switch self {
        case .pending: String(localized: "Pending")
        case .silent: String(localized: "Silent")
        case .digest: String(localized: "Digest")
        case .alert: String(localized: "Alert")
        case .urgent: String(localized: "Urgent")
        }
    }
}

/// Per-server Alerts sheet opened from a row in Account › Connections › Stadeum servers.
struct ServerAlertsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let box: BoxLink
    let onOpenGlobal: () -> Void
    let onChanged: () -> Void

    @State private var prefs = PerServerAlertPreferences.default
    @State private var counts = ServerEventCounts.zero
    @State private var serverRulesText = ""
    @State private var serverConceptName = ""
    @State private var rulesAvailable = false
    @State private var events: [ServerEvent] = []
    @State private var savingRules = false
    @State private var statusMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(box.title) · \(String(localized: "Alerts"))")
                        .font(Theme.font(16, .semibold))
                    Text(verbatim: ServerAlertSummary.statusLine(prefs: prefs, counts: counts))
                        .font(Theme.font(12))
                        .muted()
                }
                Spacer()
                Button(String(localized: "Global Alerts")) {
                    dismiss()
                    onOpenGlobal()
                }
                .buttonStyle(.peel(.outline))
                Button(String(localized: "Done")) { dismiss() }
                    .buttonStyle(.peel(.primary))
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.lg) {
                    SettingsSection(String(localized: "Server settings")) {
                        Fact(String(localized: "Enable alerts")) {
                            Text(String(localized: "Synced across your Peel devices")).muted()
                        } trailing: {
                            Toggle("", isOn: Binding(
                                get: { prefs.enabled },
                                set: { newValue in
                                    prefs.enabled = newValue
                                    savePrefs()
                                }
                            ))
                            .labelsHidden()
                        }

                        Fact(String(localized: "Filter mode")) {
                            Text(String(localized: "How Peel handles events from this server")).muted()
                        } trailing: {
                            Picker("", selection: Binding(
                                get: { prefs.mode },
                                set: { newValue in
                                    prefs.mode = newValue
                                    savePrefs()
                                }
                            )) {
                                ForEach(ServerAlertMode.allCases) { mode in
                                    Text(verbatim: mode.displayName).tag(mode)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 200)
                        }

                        Fact(String(localized: "Delivery override")) {
                            Text(String(localized: "Leave on global default to use per-tier settings")).muted()
                        } trailing: {
                            Picker("", selection: Binding<String>(
                                get: { prefs.deliveryOverride?.rawValue ?? "" },
                                set: { raw in
                                    prefs.deliveryOverride = raw.isEmpty ? nil : ServerAlertDeliveryMethod(rawValue: raw)
                                    savePrefs()
                                }
                            )) {
                                Text(String(localized: "Use global default")).tag("")
                                ForEach(ServerAlertDeliveryMethod.allCases) { method in
                                    Text(verbatim: method.displayName).tag(method.rawValue)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 200)
                        }
                    }

                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        HStack {
                            Text(verbatim: serverConceptName.isEmpty
                                 ? String(localized: "Server alert rules")
                                 : "\(String(localized: "Personal")) › \(String(localized: "Server Alerts")) › \(serverConceptName)")
                                .font(Theme.font(13, .semibold))
                            Spacer()
                            if rulesAvailable {
                                Button(String(localized: "Save rules")) { saveServerRules() }
                                    .buttonStyle(.peel(.outline))
                                    .disabled(savingRules)
                            }
                        }
                        if rulesAvailable {
                            TextEditor(text: $serverRulesText)
                                .font(.system(size: 12, design: .monospaced))
                                .frame(minHeight: 110)
                                .overlay(
                                    RoundedRectangle(cornerRadius: Theme.Radius.control)
                                        .strokeBorder(Theme.formEdge)
                                )
                        } else {
                            Text(String(localized: "Start Peel's local agent to edit Personal › Server Alerts Concept rules."))
                                .font(Theme.font(12))
                                .muted()
                        }
                    }

                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text(String(localized: "Recent saved events"))
                            .font(Theme.font(13, .semibold))
                        if events.isEmpty {
                            Text(String(localized: "No events received from this server yet."))
                                .font(Theme.font(12))
                                .muted()
                        } else {
                            VStack(spacing: Theme.Space.xs) {
                                ForEach(events.prefix(25), id: \.id) { event in
                                    ServerEventAuditRow(event: event) { interaction in
                                        recordFeedback(event: event, interaction: interaction)
                                    }
                                }
                            }
                        }
                    }

                    if let statusMessage {
                        Text(verbatim: statusMessage)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.attention)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 620, height: 560)
        .task { await reload() }
    }

    private func reload() async {
        prefs = await model.serverAlertPreferences(forHost: box.host)
        let summaries = await model.serverEventSummaries()
        let normalized = InboxEnvelope.normalizeOrigin(box.url.absoluteString)
        counts = summaries[normalized] ?? .zero
        events = await model.serverEvents(origin: normalized, limit: 50)
        if let rules = try? await model.loadServerAlertRules(for: box) {
            rulesAvailable = true
            serverConceptName = rules.serverConceptName
            serverRulesText = rules.serverPage?.docs ?? ""
        } else {
            rulesAvailable = model.serverAlertRuleStore != nil
            serverConceptName = ServerAlertNaming.serverConceptName(serverTitle: box.title, origin: normalized)
        }
    }

    private func savePrefs() {
        Task {
            do {
                try await model.setServerAlertPreferences(prefs, forHost: box.host)
                statusMessage = nil
                onChanged()
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }

    private func saveServerRules() {
        savingRules = true
        Task {
            defer { savingRules = false }
            do {
                try await model.saveServerAlertRules(serverRulesText, for: box)
                statusMessage = nil
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }

    private func recordFeedback(event: ServerEvent, interaction: ServerEventInteraction) {
        Task {
            do {
                _ = try await model.recordServerEventInteraction(
                    origin: event.origin,
                    id: event.id,
                    interaction: interaction
                )
                await reload()
                onChanged()
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }
}

/// Global Alerts sheet: Personal -> Server Alerts rules, synced delivery defaults & quiet hours,
/// device-local hardware toggles, and the All Saved Events SQLite audit log.
struct GlobalServerAlertsSheet: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case rules
        case delivery
        case audit
        var id: String { rawValue }
        var label: String {
            switch self {
            case .rules: String(localized: "Rules")
            case .delivery: String(localized: "Delivery")
            case .audit: String(localized: "Audit Log")
            }
        }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    let onChanged: () -> Void

    @State private var tab: Tab = .audit
    @State private var globalPrefs = GlobalServerAlertPreferences.default
    @State private var voiceInCar = false
    @State private var callRing = false
    @State private var globalRulesText = ""
    @State private var rulesAvailable = false
    @State private var savingRules = false
    @State private var selectedOrigin = ""
    @State private var selectedVerdict = ""
    @State private var events: [ServerEvent] = []
    @State private var statusMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text(String(localized: "Server Alerts"))
                    .font(Theme.font(16, .semibold))
                Spacer()
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { item in
                        Text(verbatim: item.label).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
                Spacer()
                Button(String(localized: "Done")) { dismiss() }
                    .buttonStyle(.peel(.primary))
            }

            Divider()

            switch tab {
            case .rules:
                rulesView
            case .delivery:
                deliveryView
            case .audit:
                auditView
            }

            if let statusMessage {
                Text(verbatim: statusMessage)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.attention)
            }
        }
        .padding(20)
        .frame(width: 720, height: 600)
        .task { await reloadAll() }
    }

    private var rulesView: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Personal › Server Alerts"))
                        .font(Theme.font(13, .semibold))
                    Text(String(localized: "Plain-English instructions and learned feedback used by your local Peel agent."))
                        .font(Theme.font(12))
                        .muted()
                }
                Spacer()
                if rulesAvailable {
                    Button(String(localized: "Save rules")) { saveGlobalRules() }
                        .buttonStyle(.peel(.primary))
                        .disabled(savingRules)
                }
            }
            if rulesAvailable {
                TextEditor(text: $globalRulesText)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.control)
                            .strokeBorder(Theme.formEdge)
                    )
            } else {
                Text(String(localized: "Start Peel's local agent to edit Personal › Server Alerts Concept rules."))
                    .font(Theme.font(12))
                    .muted()
                Spacer()
            }
        }
    }

    private var deliveryView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                SettingsSection(String(localized: "Synced delivery defaults")) {
                    deliveryRow(String(localized: "Urgent alerts"), selection: Binding(
                        get: { globalPrefs.urgentDelivery },
                        set: { globalPrefs.urgentDelivery = $0; saveGlobalPrefs() }
                    ))
                    deliveryRow(String(localized: "Standard alerts"), selection: Binding(
                        get: { globalPrefs.alertDelivery },
                        set: { globalPrefs.alertDelivery = $0; saveGlobalPrefs() }
                    ))
                    deliveryRow(String(localized: "Digest items"), selection: Binding(
                        get: { globalPrefs.digestDelivery },
                        set: { globalPrefs.digestDelivery = $0; saveGlobalPrefs() }
                    ))
                    deliveryRow(String(localized: "Silent items"), selection: Binding(
                        get: { globalPrefs.silentDelivery },
                        set: { globalPrefs.silentDelivery = $0; saveGlobalPrefs() }
                    ))
                    Fact(String(localized: "Lock screen preview")) {
                        Text(String(localized: "Show alert title and summary on the lock screen")).muted()
                    } trailing: {
                        Toggle("", isOn: Binding(
                            get: { globalPrefs.lockscreenPreview },
                            set: { globalPrefs.lockscreenPreview = $0; saveGlobalPrefs() }
                        ))
                        .labelsHidden()
                    }
                    Fact(String(localized: "Sound")) {
                        Text(String(localized: "Leave blank for the system default")).muted()
                    } trailing: {
                        TextField(String(localized: "Default"), text: Binding(
                            get: { globalPrefs.sound },
                            set: { globalPrefs.sound = $0; saveGlobalPrefs() }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                    }
                }

                SettingsSection(String(localized: "Quiet hours")) {
                    Fact(String(localized: "Enable quiet hours")) {
                        Text(String(localized: "Synced across devices in 24-hour local time")).muted()
                    } trailing: {
                        Toggle("", isOn: Binding(
                            get: { globalPrefs.quietHoursEnabled },
                            set: { globalPrefs.quietHoursEnabled = $0; saveGlobalPrefs() }
                        ))
                        .labelsHidden()
                    }
                    if globalPrefs.quietHoursEnabled {
                        Fact(String(localized: "Start time")) {
                            Text(verbatim: "HH:mm").muted()
                        } trailing: {
                            TextField("22:00", text: Binding(
                                get: { globalPrefs.quietStart },
                                set: { globalPrefs.quietStart = $0; saveGlobalPrefs() }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        }
                        Fact(String(localized: "End time")) {
                            Text(verbatim: "HH:mm").muted()
                        } trailing: {
                            TextField("07:00", text: Binding(
                                get: { globalPrefs.quietEnd },
                                set: { globalPrefs.quietEnd = $0; saveGlobalPrefs() }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 90)
                        }
                    }
                }

                SettingsSection(String(localized: "This device only")) {
                    Fact(String(localized: "Voice readout in car")) {
                        Text(String(localized: "Read urgent alerts aloud on car audio (device local)")).muted()
                    } trailing: {
                        Toggle("", isOn: Binding(
                            get: { voiceInCar },
                            set: { newValue in
                                voiceInCar = newValue
                                Task { try? await model.setAlertVoiceInCar(newValue) }
                            }
                        ))
                        .labelsHidden()
                    }
                    Fact(String(localized: "Incoming call-style ring")) {
                        Text(String(localized: "Allow call-style ringing on this device (device local)")).muted()
                    } trailing: {
                        Toggle("", isOn: Binding(
                            get: { callRing },
                            set: { newValue in
                                callRing = newValue
                                Task { try? await model.setAlertCallRing(newValue) }
                            }
                        ))
                        .labelsHidden()
                    }
                }
            }
        }
    }

    private func deliveryRow(
        _ title: String,
        selection: Binding<ServerAlertDeliveryMethod>
    ) -> some View {
        Fact(title) {
            EmptyView()
        } trailing: {
            Picker("", selection: selection) {
                ForEach(ServerAlertDeliveryMethod.allCases) { method in
                    Text(verbatim: method.displayName).tag(method)
                }
            }
            .labelsHidden()
            .frame(width: 170)
        }
    }

    private var auditView: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(spacing: Theme.Space.sm) {
                Picker("", selection: $selectedOrigin) {
                    Text(String(localized: "All servers")).tag("")
                    ForEach(model.boxes.links) { box in
                        Text(verbatim: box.title).tag(InboxEnvelope.normalizeOrigin(box.url.absoluteString))
                    }
                }
                .labelsHidden()
                .frame(width: 180)
                .onChange(of: selectedOrigin) { _, _ in Task { await reloadEvents() } }

                Picker("", selection: $selectedVerdict) {
                    Text(String(localized: "All verdicts")).tag("")
                    ForEach(ServerEventVerdict.allCases, id: \.rawValue) { verdict in
                        Text(verbatim: verdict.displayName).tag(verdict.rawValue)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
                .onChange(of: selectedVerdict) { _, _ in Task { await reloadEvents() } }

                Spacer()
                Button(String(localized: "Refresh")) { Task { await reloadEvents() } }
                    .buttonStyle(.peel(.outline))
            }

            if events.isEmpty {
                VStack(spacing: Theme.Space.xs) {
                    Text(String(localized: "No saved server events match this filter."))
                        .font(Theme.font(13))
                        .muted()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: Theme.Space.xs) {
                        ForEach(events, id: \.id) { event in
                            ServerEventAuditRow(event: event) { interaction in
                                recordFeedback(event: event, interaction: interaction)
                            }
                        }
                    }
                }
            }
        }
    }

    private func reloadAll() async {
        globalPrefs = await model.globalServerAlertPreferences()
        voiceInCar = await model.alertVoiceInCar()
        callRing = await model.alertCallRing()
        if let rules = try? await model.loadServerAlertRules(for: nil) {
            rulesAvailable = true
            globalRulesText = rules.globalPage?.docs ?? ""
        } else {
            rulesAvailable = model.serverAlertRuleStore != nil
        }
        await reloadEvents()
    }

    private func reloadEvents() async {
        let origin = selectedOrigin.isEmpty ? nil : selectedOrigin
        let verdict = selectedVerdict.isEmpty ? nil : ServerEventVerdict(rawValue: selectedVerdict)
        events = await model.serverEvents(origin: origin, verdict: verdict, limit: 200)
    }

    private func saveGlobalPrefs() {
        Task {
            do {
                try await model.setGlobalServerAlertPreferences(globalPrefs)
                statusMessage = nil
                onChanged()
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }

    private func saveGlobalRules() {
        savingRules = true
        Task {
            defer { savingRules = false }
            do {
                try await model.saveGlobalServerAlertRules(globalRulesText)
                statusMessage = nil
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }

    private func recordFeedback(event: ServerEvent, interaction: ServerEventInteraction) {
        Task {
            do {
                _ = try await model.recordServerEventInteraction(
                    origin: event.origin,
                    id: event.id,
                    interaction: interaction
                )
                await reloadEvents()
                if let rules = try? await model.loadServerAlertRules(for: nil) {
                    globalRulesText = rules.globalPage?.docs ?? ""
                }
                onChanged()
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }
}

/// One row in the SQLite `server_event` audit log with one-tap feedback buttons.
private struct ServerEventAuditRow: View {
    let event: ServerEvent
    let onFeedback: (ServerEventInteraction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                Text(verbatim: event.title)
                    .font(Theme.font(13, .semibold))
                    .lineLimit(1)
                Spacer()
                Text(verbatim: event.verdict.displayName)
                    .font(Theme.font(11, .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Theme.formEdge.opacity(0.4)))
                Text(event.receivedAt, style: .relative)
                    .font(Theme.font(11))
                    .muted()
            }
            if let summary = event.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(Theme.font(12))
                    .muted()
                    .lineLimit(2)
            }
            HStack(spacing: Theme.Space.sm) {
                Text(verbatim: "\(ServerAlertNaming.hostLabel(from: event.origin)) · \(event.kind)")
                    .font(Theme.font(11))
                    .muted()
                if let reason = event.verdictReason, !reason.isEmpty {
                    Text(verbatim: "· \(reason)")
                        .font(Theme.font(11))
                        .muted()
                        .lineLimit(1)
                }
                if event.graphRefID != nil {
                    Text(String(localized: "In memory"))
                        .font(Theme.font(11, .medium))
                        .muted()
                }
                Spacer()
                Button(String(localized: "Always alert me")) {
                    onFeedback(.wanted)
                }
                .buttonStyle(.peel(event.userFeedback == .wanted ? .primary : .outline))
                .controlSize(.small)

                Button(String(localized: "Show less like this")) {
                    onFeedback(.noisy)
                }
                .buttonStyle(.peel(event.userFeedback == .noisy ? .primary : .outline))
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.control)
                .fill(Theme.sidebar.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(Theme.formEdge)
        )
    }
}
