import PeelCore
import PeelUI
import SwiftUI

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

/// Per-server Alerts sheet on iOS, opened from You › Stadeum servers.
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
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: ServerAlertSummary.statusLine(prefs: prefs, counts: counts))
                        .foregroundStyle(Theme.quietText(on: .raised))
                    Toggle(String(localized: "Enable alerts"), isOn: Binding(
                        get: { prefs.enabled },
                        set: { prefs.enabled = $0; savePrefs() }
                    ))
                    Picker(String(localized: "Filter mode"), selection: Binding(
                        get: { prefs.mode },
                        set: { prefs.mode = $0; savePrefs() }
                    )) {
                        ForEach(ServerAlertMode.allCases) { mode in
                            Text(verbatim: mode.displayName).tag(mode)
                        }
                    }
                    Picker(String(localized: "Delivery override"), selection: Binding<String>(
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
                } header: {
                    Text(String(localized: "Server settings"))
                } footer: {
                    Text(String(localized: "Synced across your Peel devices"))
                }

                Section {
                    if rulesAvailable {
                        TextEditor(text: $serverRulesText)
                            .frame(minHeight: 110)
                        Button(String(localized: "Save rules")) { saveServerRules() }
                            .disabled(savingRules)
                    } else {
                        Text(String(localized: "Personal › Server Alerts Concept rules sync from your Mac or Peel Home agent."))
                            .foregroundStyle(Theme.quietText(on: .raised))
                    }
                } header: {
                    Text(verbatim: serverConceptName.isEmpty
                         ? String(localized: "Server alert rules")
                         : "\(String(localized: "Server Alerts")) › \(serverConceptName)")
                }

                Section(String(localized: "Recent saved events")) {
                    if events.isEmpty {
                        Text(String(localized: "No events received from this server yet."))
                            .foregroundStyle(Theme.quietText(on: .raised))
                    } else {
                        ForEach(events.prefix(25), id: \.id) { event in
                            PhoneServerEventRow(event: event) { interaction in
                                recordFeedback(event: event, interaction: interaction)
                            }
                        }
                    }
                }

                if let statusMessage {
                    Section {
                        Text(verbatim: statusMessage)
                            .foregroundStyle(Theme.attention)
                    }
                }
            }
            .navigationTitle(box.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Global Alerts")) {
                        dismiss()
                        onOpenGlobal()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
            .task { await reload() }
        }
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

/// Global Alerts sheet on iOS: Rules, synced Delivery & Quiet Hours, and All Saved Events audit log.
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
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { item in
                        Text(verbatim: item.label).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                switch tab {
                case .rules:
                    Form {
                        Section {
                            if rulesAvailable {
                                TextEditor(text: $globalRulesText)
                                    .frame(minHeight: 180)
                                Button(String(localized: "Save rules")) { saveGlobalRules() }
                                    .disabled(savingRules)
                            } else {
                                Text(String(localized: "Personal › Server Alerts Concept rules sync from your Mac or Peel Home agent."))
                                    .foregroundStyle(Theme.quietText(on: .raised))
                            }
                        } header: {
                            Text(String(localized: "Personal › Server Alerts"))
                        }
                    }
                case .delivery:
                    Form {
                        Section(String(localized: "Synced delivery defaults")) {
                            deliveryPicker(String(localized: "Urgent alerts"), selection: Binding(
                                get: { globalPrefs.urgentDelivery },
                                set: { globalPrefs.urgentDelivery = $0; saveGlobalPrefs() }
                            ))
                            deliveryPicker(String(localized: "Standard alerts"), selection: Binding(
                                get: { globalPrefs.alertDelivery },
                                set: { globalPrefs.alertDelivery = $0; saveGlobalPrefs() }
                            ))
                            deliveryPicker(String(localized: "Digest items"), selection: Binding(
                                get: { globalPrefs.digestDelivery },
                                set: { globalPrefs.digestDelivery = $0; saveGlobalPrefs() }
                            ))
                            deliveryPicker(String(localized: "Silent items"), selection: Binding(
                                get: { globalPrefs.silentDelivery },
                                set: { globalPrefs.silentDelivery = $0; saveGlobalPrefs() }
                            ))
                            Toggle(String(localized: "Lock screen preview"), isOn: Binding(
                                get: { globalPrefs.lockscreenPreview },
                                set: { globalPrefs.lockscreenPreview = $0; saveGlobalPrefs() }
                            ))
                            TextField(String(localized: "Sound"), text: Binding(
                                get: { globalPrefs.sound },
                                set: { globalPrefs.sound = $0; saveGlobalPrefs() }
                            ))
                        }

                        Section(String(localized: "Quiet hours")) {
                            Toggle(String(localized: "Enable quiet hours"), isOn: Binding(
                                get: { globalPrefs.quietHoursEnabled },
                                set: { globalPrefs.quietHoursEnabled = $0; saveGlobalPrefs() }
                            ))
                            if globalPrefs.quietHoursEnabled {
                                TextField(String(localized: "Start time"), text: Binding(
                                    get: { globalPrefs.quietStart },
                                    set: { globalPrefs.quietStart = $0; saveGlobalPrefs() }
                                ))
                                TextField(String(localized: "End time"), text: Binding(
                                    get: { globalPrefs.quietEnd },
                                    set: { globalPrefs.quietEnd = $0; saveGlobalPrefs() }
                                ))
                            }
                        }

                        Section(String(localized: "This device only")) {
                            Toggle(String(localized: "Voice readout in car"), isOn: Binding(
                                get: { voiceInCar },
                                set: { newValue in
                                    voiceInCar = newValue
                                    Task { try? await model.setAlertVoiceInCar(newValue) }
                                }
                            ))
                            Toggle(String(localized: "Incoming call-style ring"), isOn: Binding(
                                get: { callRing },
                                set: { newValue in
                                    callRing = newValue
                                    Task { try? await model.setAlertCallRing(newValue) }
                                }
                            ))
                        }
                    }
                case .audit:
                    Form {
                        Section {
                            Picker(String(localized: "Server"), selection: $selectedOrigin) {
                                Text(String(localized: "All servers")).tag("")
                                ForEach(model.boxes.links) { box in
                                    Text(verbatim: box.title).tag(InboxEnvelope.normalizeOrigin(box.url.absoluteString))
                                }
                            }
                            .onChange(of: selectedOrigin) { _, _ in Task { await reloadEvents() } }

                            Picker(String(localized: "Verdict"), selection: $selectedVerdict) {
                                Text(String(localized: "All verdicts")).tag("")
                                ForEach(ServerEventVerdict.allCases, id: \.rawValue) { verdict in
                                    Text(verbatim: verdict.displayName).tag(verdict.rawValue)
                                }
                            }
                            .onChange(of: selectedVerdict) { _, _ in Task { await reloadEvents() } }
                        }

                        Section(String(localized: "All saved events")) {
                            if events.isEmpty {
                                Text(String(localized: "No saved server events match this filter."))
                                    .foregroundStyle(Theme.quietText(on: .raised))
                            } else {
                                ForEach(events, id: \.id) { event in
                                    PhoneServerEventRow(event: event) { interaction in
                                        recordFeedback(event: event, interaction: interaction)
                                    }
                                }
                            }
                        }
                    }
                }

                if let statusMessage {
                    Text(verbatim: statusMessage)
                        .font(.footnote)
                        .foregroundStyle(Theme.attention)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle(String(localized: "Server Alerts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
            .task { await reloadAll() }
        }
    }

    private func deliveryPicker(
        _ title: String,
        selection: Binding<ServerAlertDeliveryMethod>
    ) -> some View {
        Picker(title, selection: selection) {
            ForEach(ServerAlertDeliveryMethod.allCases) { method in
                Text(verbatim: method.displayName).tag(method)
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
                onChanged()
            } catch {
                statusMessage = PeelError.readable(error)
            }
        }
    }
}

private struct PhoneServerEventRow: View {
    let event: ServerEvent
    let onFeedback: (ServerEventInteraction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: event.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer()
                Text(verbatim: event.verdict.displayName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.quietText(on: .raised))
            }
            if let summary = event.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.footnote)
                    .foregroundStyle(Theme.quietText(on: .raised))
                    .lineLimit(2)
            }
            Text(verbatim: [
                ServerAlertNaming.hostLabel(from: event.origin),
                event.kind,
                event.verdictReason
            ].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(Theme.quietText(on: .raised))
            HStack(spacing: 8) {
                Button(String(localized: "Always alert me")) {
                    onFeedback(.wanted)
                }
                .buttonStyle(.bordered)
                .tint(event.userFeedback == .wanted ? .accentColor : .secondary)
                .controlSize(.small)

                Button(String(localized: "Show less like this")) {
                    onFeedback(.noisy)
                }
                .buttonStyle(.bordered)
                .tint(event.userFeedback == .noisy ? .accentColor : .secondary)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}
