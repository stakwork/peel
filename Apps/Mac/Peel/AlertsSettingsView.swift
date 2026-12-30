import PeelCore
import PeelUI
import SwiftUI

/// Settings › Alerts on Mac: manage availability status (advertised to linked
/// Stadeums via `stadeum/alerts/set-status`), alert interests, notification
/// preferences, and the personal alert inbox.
struct AlertsSettingsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            AlertStatusSection()
            AlertInterestsSection()
            AlertPreferencesSection()
            AlertInboxSection()
        }
    }
}

private struct AlertStatusSection: View {
    @Environment(AppModel.self) private var model
    @State private var selectedState: UserAvailability = .available
    @State private var noteText: String = ""
    @State private var advertiseAll: Bool = true
    @State private var saving: Bool = false

    var body: some View {
        SettingsSection(String(localized: "Availability status")) {
            Fact(String(localized: "Status")) {
                Picker("", selection: $selectedState) {
                    ForEach(UserAvailability.allCases, id: \.self) { state in
                        Text(state.displayName).tag(state)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 200)
            }
            Fact(String(localized: "Note")) {
                TextField("Optional status note", text: $noteText)
                    .textFieldStyle(.roundedBorder)
            }
            Fact(String(localized: "Advertise")) {
                Toggle("Advertise to all linked Stadeum servers", isOn: $advertiseAll)
                    .toggleStyle(.checkbox)
            }
            Fact(String(localized: "Sync")) {
                HStack(spacing: 8) {
                    Button {
                        saving = true
                        Task {
                            let targets = advertiseAll ? [UserStatus.allStadeums] : []
                            await model.alerts.setStatus(
                                state: selectedState,
                                note: noteText,
                                until: nil,
                                advertiseTo: targets,
                                links: model.boxes.links,
                                sourceDevice: "peel-mac"
                            )
                            saving = false
                        }
                    } label: {
                        Text(saving ? "Updating…" : "Save & Advertise")
                    }
                    .buttonStyle(.peel(.primary))
                    .disabled(saving)

                    if model.boxes.links.isEmpty {
                        Text("Link a Stadeum server in Connections to advertise status.")
                            .muted()
                    }
                }
            }
            if !model.alerts.statusSyncErrors.isEmpty {
                let firstError = model.alerts.statusSyncErrors.values.first ?? ""
                Text("Status sync warning: \(firstError)")
                    .foregroundStyle(Theme.attention)
                    .font(Theme.font(12))
            }
        }
        .onAppear {
            selectedState = model.alerts.userStatus.state
            noteText = model.alerts.userStatus.note ?? ""
            advertiseAll = model.alerts.userStatus.advertiseTo.contains(UserStatus.allStadeums)
        }
    }
}

private struct AlertInterestsSection: View {
    @Environment(AppModel.self) private var model
    @State private var name: String = ""
    @State private var systemsText: String = ""
    @State private var tagsText: String = ""
    @State private var minSeverity: AlertSeverity = .warning
    @State private var priority: AlertPriority = .normal

    var body: some View {
        SettingsSection(String(localized: "Alert interests")) {
            if model.alerts.interests.isEmpty {
                Fact(String(localized: "Interests")) {
                    Text("No interests configured yet. Add one below to filter which alerts interrupt you.")
                        .muted()
                }
            } else {
                ForEach(model.alerts.interests) { interest in
                    AlertInterestRow(interest: interest)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Add interest").font(Theme.font(12, .semibold))
                TextField("Interest name (e.g. Production Gateway)", text: $name)
                    .textFieldStyle(.roundedBorder)
                HStack(spacing: 8) {
                    TextField("Systems (comma-separated)", text: $systemsText)
                        .textFieldStyle(.roundedBorder)
                    TextField("Tags (comma-separated)", text: $tagsText)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: 12) {
                    Picker("Min severity", selection: $minSeverity) {
                        ForEach(AlertSeverity.allCases, id: \.self) { sev in
                            Text(sev.displayName).tag(sev)
                        }
                    }
                    .frame(maxWidth: 180)
                    Picker("Priority", selection: $priority) {
                        ForEach(AlertPriority.allCases, id: \.self) { prio in
                            Text(prio.displayName).tag(prio)
                        }
                    }
                    .frame(maxWidth: 180)
                    Spacer()
                    Button("Add") {
                        let systems = systemsText.split(separator: ",").map(String.init)
                        let tags = tagsText.split(separator: ",").map(String.init)
                        model.alerts.addInterest(
                            name: name,
                            systems: systems,
                            tags: tags,
                            minSeverity: minSeverity,
                            priority: priority
                        )
                        name = ""
                        systemsText = ""
                        tagsText = ""
                    }
                    .buttonStyle(.peel(.primary))
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.top, 4)
        }
    }
}

private struct AlertInterestRow: View {
    @Environment(AppModel.self) private var model
    let interest: AlertInterest

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Toggle("", isOn: Binding(
                get: { interest.enabled },
                set: { _ in model.alerts.toggleInterest(id: interest.interestId) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)

            VStack(alignment: .leading, spacing: 2) {
                Text(interest.name).font(Theme.font(13, .medium))
                Text(subtitle).muted().font(Theme.font(11))
            }
            Spacer()
            Button("Remove") {
                model.alerts.deleteInterest(id: interest.interestId)
            }
            .buttonStyle(.peel(.outline))
        }
    }

    private var subtitle: String {
        var parts: [String] = ["Min: \(interest.minSeverity.displayName)", "Priority: \(interest.priority.displayName)"]
        if !interest.systems.isEmpty {
            parts.append("Systems: \(interest.systems.joined(separator: ", "))")
        }
        if !interest.tags.isEmpty {
            parts.append("Tags: \(interest.tags.joined(separator: ", "))")
        }
        return parts.joined(separator: " · ")
    }
}

private struct AlertPreferencesSection: View {
    @Environment(AppModel.self) private var model
    @State private var deliveryStyle: AlertDeliveryStyle = .bannerAndSound
    @State private var allowCriticalOverride: Bool = true
    @State private var autoAckLowSeverity: Bool = false
    @State private var quietHoursEnabled: Bool = false
    @State private var quietStartHour: Int = 22
    @State private var quietEndHour: Int = 7

    var body: some View {
        SettingsSection(String(localized: "Notification preferences")) {
            Fact(String(localized: "Delivery")) {
                Picker("", selection: $deliveryStyle) {
                    ForEach(AlertDeliveryStyle.allCases, id: \.self) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 200)
            }
            Fact(String(localized: "Overrides")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Allow critical alerts during Do Not Disturb / Quiet Hours", isOn: $allowCriticalOverride)
                        .toggleStyle(.checkbox)
                    Toggle("Auto-acknowledge low-severity (info) alerts silently", isOn: $autoAckLowSeverity)
                        .toggleStyle(.checkbox)
                }
            }
            Fact(String(localized: "Quiet hours")) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Enable daily quiet hours", isOn: $quietHoursEnabled)
                        .toggleStyle(.checkbox)
                    if quietHoursEnabled {
                        HStack(spacing: 8) {
                            Stepper("Start: \(String(format: "%02d:00", quietStartHour))", value: $quietStartHour, in: 0...23)
                            Stepper("End: \(String(format: "%02d:00", quietEndHour))", value: $quietEndHour, in: 0...23)
                        }
                    }
                }
            }
            Fact(String(localized: "Save")) {
                Button("Save preferences") {
                    let quiet = quietHoursEnabled
                        ? QuietHours(enabled: true, startMinute: quietStartHour * 60, endMinute: quietEndHour * 60)
                        : nil
                    model.alerts.saveGlobalPreference(
                        deliveryStyle: deliveryStyle,
                        allowCriticalOverride: allowCriticalOverride,
                        autoAckLowSeverity: autoAckLowSeverity,
                        quietHours: quiet
                    )
                }
                .buttonStyle(.peel(.primary))
            }
        }
        .onAppear {
            let pref = model.alerts.globalPreference
            deliveryStyle = pref.deliveryStyle
            allowCriticalOverride = pref.allowCriticalOverride
            autoAckLowSeverity = pref.autoAckLowSeverity
            if let qh = pref.quietHours, qh.enabled {
                quietHoursEnabled = true
                quietStartHour = qh.startMinute / 60
                quietEndHour = qh.endMinute / 60
            }
        }
    }
}

private struct AlertInboxSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsSection(String(localized: "Alert inbox")) {
            Fact(String(localized: "Sync")) {
                HStack(spacing: 8) {
                    Button {
                        Task {
                            await model.alerts.pullNow(links: model.boxes.links, notifier: model.notifier)
                        }
                    } label: {
                        Text(model.alerts.isSyncing ? "Pulling…" : "Pull alerts now")
                    }
                    .buttonStyle(.peel(.primary))
                    .disabled(model.alerts.isSyncing || model.boxes.links.isEmpty)

                    if let err = model.alerts.lastError {
                        Text(err).foregroundStyle(Theme.attention).font(Theme.font(12))
                    }
                }
            }

            let visibleItems = model.alerts.inbox.filter { $0.userState != .dismissed }
            if visibleItems.isEmpty {
                Fact(String(localized: "Inbox")) {
                    Text("No alerts in your inbox.").muted()
                }
            } else {
                ForEach(visibleItems) { item in
                    AlertInboxRow(item: item)
                }
            }
        }
    }
}

private struct AlertInboxRow: View {
    @Environment(AppModel.self) private var model
    let item: AlertInboxItem

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.severity.displayName.uppercased())
                    .font(Theme.font(10, .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Theme.sidebar)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                Text(item.title).font(Theme.font(13, .semibold))
                Spacer()
                Text(item.triageVerdict.displayName)
                    .muted()
                    .font(Theme.font(11))
            }
            Text("\(item.system) — \(item.summary)")
                .muted()
                .font(Theme.font(12))
            if !item.triageReason.isEmpty {
                Text(item.triageReason)
                    .muted()
                    .font(Theme.font(11))
            }
            HStack(spacing: 8) {
                if item.userState != .acked {
                    Button("Acknowledge") {
                        Task { await model.alerts.acknowledge(item, links: model.boxes.links) }
                    }
                    .buttonStyle(.peel(.primary))
                } else {
                    Text("Acknowledged").muted().font(Theme.font(11))
                }
                Button("Dismiss") {
                    model.alerts.dismiss(item)
                }
                .buttonStyle(.peel(.outline))
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }
}
