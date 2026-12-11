import PeelCore
import PeelUI
import SwiftUI

/// Account › Profile › Messaging protocols: opt-in catalog for adding Signal
/// and/or Nostr on demand (activating the plugin and launching its setup flow)
/// or removing them (unlinking and wiping local protocol chats, media, and
/// credentials per `d3 = b`).
struct MessagingProtocolsSection: View {
    @Environment(AppModel.self) private var model

    @State private var busy: MessagingProtocolID?
    @State private var problem: String?
    @State private var inlineSetup: Set<MessagingProtocolID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsSection(String(localized: "Messaging protocols")) {
                ForEach(AppModel.messagingProtocolCatalog) { descriptor in
                    ProtocolCatalogRow(
                        descriptor: descriptor,
                        enabled: model.isProtocolEnabled(descriptor.id),
                        busy: busy == descriptor.id,
                        onAdd: { add(descriptor.id) },
                        onConfigure: { openSetup(for: descriptor.id) },
                        onRemove: { await remove(descriptor.id) }
                    )
                }
            }
            if let problem {
                Text(problem)
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            if model.agent == nil {
                if inlineSetup.contains(.signal), model.isProtocolEnabled(.signal) {
                    SignalSection()
                }
                if inlineSetup.contains(.nostr), model.isProtocolEnabled(.nostr) {
                    NostrSection()
                }
            }
        }
    }

    private func add(_ id: MessagingProtocolID) {
        guard busy == nil else { return }
        busy = id
        problem = nil
        Task {
            do {
                try await model.enableProtocol(id)
                openSetup(for: id)
            } catch {
                problem = PeelError.problem(error)
            }
            busy = nil
        }
    }

    private func openSetup(for id: MessagingProtocolID) {
        if model.agent != nil {
            model.accountPage = .connections
        } else {
            inlineSetup.insert(id)
        }
    }

    private func remove(_ id: MessagingProtocolID) async {
        guard busy == nil else { return }
        busy = id
        problem = nil
        do {
            try await model.disableAndWipeProtocol(id)
            inlineSetup.remove(id)
        } catch {
            problem = PeelError.problem(error)
        }
        busy = nil
    }
}

private struct ProtocolCatalogRow: View {
    let descriptor: MessagingPluginDescriptor
    let enabled: Bool
    let busy: Bool
    let onAdd: () -> Void
    let onConfigure: () -> Void
    let onRemove: () async -> Void

    @State private var removing = false

    var body: some View {
        Fact(descriptor.displayName) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    protocolIcon
                    Text(descriptor.displayName)
                        .font(Theme.font(13, .medium))
                    if enabled {
                        Text(String(localized: "Enabled"))
                            .font(Theme.font(11, .semibold))
                            .foregroundStyle(brandColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(brandColor.opacity(0.12), in: Capsule())
                    }
                }
                Text(descriptor.subtitle)
                    .muted()
                    .fixedSize(horizontal: false, vertical: true)
                if enabled {
                    HStack(spacing: 8) {
                        if !removing {
                            Button(String(localized: "Configure"), action: onConfigure)
                                .buttonStyle(.peel(.outline))
                                .disabled(busy)
                        }
                        InlineConfirm(
                            trigger: String(localized: "Remove"),
                            prompt: String(localized: "Remove \(descriptor.displayName)?"),
                            explanation: String(localized: "Unlinks your \(descriptor.displayName) account and permanently deletes all local \(descriptor.displayName) chats, media, and credentials from Peel."),
                            confirm: String(localized: "Remove"),
                            alignment: .leading,
                            confirming: $removing
                        ) {
                            await onRemove()
                        }
                    }
                    .padding(.top, 2)
                }
            }
        } trailing: {
            if !enabled {
                Button(busy ? String(localized: "Adding…") : String(localized: "Add"), action: onAdd)
                    .buttonStyle(.peel(.outline))
                    .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private var protocolIcon: some View {
        switch descriptor.id {
        case .signal:
            SignalLogo(size: 18)
        case .nostr:
            NostrLogo(size: 18)
        }
    }

    private var brandColor: Color {
        switch descriptor.id {
        case .signal: SignalBrand.blue
        case .nostr: NostrBrand.purple
        }
    }
}
