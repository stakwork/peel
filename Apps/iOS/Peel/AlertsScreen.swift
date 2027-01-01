import PeelCore
import PeelUI
import SwiftUI

/// You › Alerts on iPhone: manage availability status (advertised via
/// `stadeum/alerts/set-status`), alert interests, notification preferences,
/// and the personal alert inbox.
struct AlertsScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            IOSAlertStatusSection()
            IOSAlertInterestsSection()
            IOSAlertPreferencesSection()
            IOSAlertInboxSection()
        }
        .navigationTitle("Alerts")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task {
                        await model.alerts.pullNow(links: model.boxes.links, notifier: model.notifier)
                    }
                } label: {
                    if model.alerts.isSyncing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(model.alerts.isSyncing || model.boxes.links.isEmpty)
            }
        }
    }
}

private struct IOSAlertStatusSection: View {
    @Environment(AppModel.self) private var model
    @State private var selectedState: UserAvailability = .available
    @State private var noteText: String = ""
    @State private var advertiseAll: Bool = true
    @State private var saving: Bool = false

    var body: some View {
        Section {
            Picker("Status", selection: $selectedState) {
                ForEach(UserAvailability.allCases, id: \.self) { state in
                    Text(state.displayName).tag(state)
                }
            }
            TextField("Optional status note", text: $noteText)
            Toggle("Advertise to all linked Stadeums", isOn: $advertiseAll)
            Button(saving ? "Updating…" : "Save & Advertise") {
                saving = true
                Task {
                    let targets = advertiseAll ? [UserStatus.allStadeums] : []
                    await model.alerts.setStatus(
                        state: selectedState,
                        note: noteText,
                        until: nil,
                        advertiseTo: targets,
                        links: model.boxes.links,
                        sourceDevice: "peel-ios"
                    )
                    saving = false
                }
            }
            .disabled(saving)
            if let firstError = model.alerts.statusSyncErrors.values.first {
                Text("Status sync warning: \(firstError)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            PhoneSectionHeader("Availability Status")
        }
        .phoneRows(.grouped)
        .onAppear {
            selectedState = model.alerts.userStatus.state
            noteText = model.alerts.userStatus.note ?? ""
            advertiseAll = model.alerts.userStatus.advertiseTo.contains(UserStatus.allStadeums)
        }
    }
}

private struct IOSAlertInterestsSection: View {
    @Environment(AppModel.self) private var model
    @State private var name: String = ""
    @State private var systemsText: String = ""
    @State private var tagsText: String = ""
    @State private var minSeverity: AlertSeverity = .warning
    @State private var priority: AlertPriority = .normal

    var body: some View {
        Section {
            ForEach(model.alerts.interests) { interest in
                HStack {
                    Toggle(isOn: Binding(
                        get: { interest.enabled },
                        set: { _ in model.alerts.toggleInterest(id: interest.interestId) }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(interest.name)
                            Text("\(interest.minSeverity.displayName)+ · \(interest.priority.displayName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) {
                        model.alerts.deleteInterest(id: interest.interestId)
                    }
                }
            }
            TextField("New interest name", text: $name)
            TextField("Systems (comma-separated)", text: $systemsText)
            TextField("Tags (comma-separated)", text: $tagsText)
            Picker("Min severity", selection: $minSeverity) {
                ForEach(AlertSeverity.allCases, id: \.self) { sev in
                    Text(sev.displayName).tag(sev)
                }
            }
            Picker("Priority", selection: $priority) {
                ForEach(AlertPriority.allCases, id: \.self) { prio in
                    Text(prio.displayName).tag(prio)
                }
            }
            Button("Add Interest") {
                model.alerts.addInterest(
                    name: name,
                    systems: systemsText.split(separator: ",").map(String.init),
                    tags: tagsText.split(separator: ",").map(String.init),
                    minSeverity: minSeverity,
                    priority: priority
                )
                name = ""
                systemsText = ""
                tagsText = ""
            }
            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            PhoneSectionHeader("Alert Interests")
        }
        .phoneRows(.grouped)
    }
}

private struct IOSAlertPreferencesSection: View {
    @Environment(AppModel.self) private var model
    @State private var deliveryStyle: AlertDeliveryStyle = .bannerAndSound
    @State private var allowCriticalOverride: Bool = true
    @State private var autoAckLowSeverity: Bool = false
    @State private var quietHoursEnabled: Bool = false
    @State private var quietStartHour: Int = 22
    @State private var quietEndHour: Int = 7

    var body: some View {
        Section {
            Picker("Delivery", selection: $deliveryStyle) {
                ForEach(AlertDeliveryStyle.allCases, id: \.self) { style in
                    Text(style.displayName).tag(style)
                }
            }
            Toggle("Critical overrides DND / Quiet Hours", isOn: $allowCriticalOverride)
            Toggle("Auto-ack low-severity alerts", isOn: $autoAckLowSeverity)
            Toggle("Quiet hours", isOn: $quietHoursEnabled)
            if quietHoursEnabled {
                Stepper("Start: \(String(format: "%02d:00", quietStartHour))", value: $quietStartHour, in: 0...23)
                Stepper("End: \(String(format: "%02d:00", quietEndHour))", value: $quietEndHour, in: 0...23)
            }
            Button("Save Preferences") {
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
        } header: {
            PhoneSectionHeader("Notification Preferences")
        }
        .phoneRows(.grouped)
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

private struct IOSAlertInboxSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if let err = model.alerts.lastError {
                Text(err).font(.caption).foregroundStyle(.secondary)
            }
            let visible = model.alerts.inbox.filter { $0.userState != .dismissed }
            if visible.isEmpty {
                Text("No alerts in your inbox.").foregroundStyle(.secondary)
            } else {
                ForEach(visible) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.severity.displayName.uppercased()).font(.caption2.bold())
                            Text(item.title).font(.subheadline.bold())
                            Spacer()
                            Text(item.triageVerdict.displayName).font(.caption).foregroundStyle(.secondary)
                        }
                        Text("\(item.system) — \(item.summary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack {
                            if item.userState != .acked {
                                Button("Acknowledge") {
                                    Task { await model.alerts.acknowledge(item, links: model.boxes.links) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            } else {
                                Text("Acknowledged").font(.caption).foregroundStyle(.secondary)
                            }
                            Button("Dismiss") {
                                model.alerts.dismiss(item)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            PhoneSectionHeader("Alert Inbox")
        }
        .phoneRows(.grouped)
    }
}
