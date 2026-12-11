import PeelCore
import PeelUI
import SwiftUI

/// You › Messaging Protocols (iPhone): opt-in catalog where users can add
/// Signal and/or Nostr on demand (activating the plugin and launching its setup
/// flow) or remove them (with confirmation warning that removal unlinks and
/// wipes local protocol chats, media, and credentials per `d3 = b`).
struct MessagingProtocolsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router

    @State private var busy: MessagingProtocolID?
    @State private var problem: String?

    var body: some View {
        List {
            ForEach(AppModel.messagingProtocolCatalog) { descriptor in
                let enabled = model.isProtocolEnabled(descriptor.id)
                Section {
                    HStack(spacing: 12) {
                        protocolIcon(for: descriptor.id)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(descriptor.displayName)
                                    .phoneFont(.row)
                                if enabled {
                                    Text(String(localized: "Enabled"))
                                        .font(Theme.font(11, .semibold))
                                        .foregroundStyle(brandColor(for: descriptor.id))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(brandColor(for: descriptor.id).opacity(0.12), in: Capsule())
                                }
                            }
                            Text(descriptor.subtitle)
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        }
                    }
                    .padding(.vertical, 4)

                    if enabled {
                        NavigationLink(value: route(for: descriptor.id)) {
                            Text(String(localized: "Set up \(descriptor.displayName)"))
                        }
                        ConfirmInPlace(
                            trigger: String(localized: "Remove \(descriptor.displayName)"),
                            explanation: String(localized: "Unlinks your \(descriptor.displayName) account and permanently deletes all local \(descriptor.displayName) chats, media, and credentials from Peel."),
                            confirm: String(localized: "Remove")
                        ) {
                            await remove(descriptor.id)
                        }
                    } else {
                        Button(busy == descriptor.id
                               ? String(localized: "Adding \(descriptor.displayName)…")
                               : String(localized: "Add \(descriptor.displayName)")) {
                            add(descriptor.id)
                        }
                        .disabled(busy != nil)
                    }
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
            }

            if let problem {
                Section {
                    ProblemText(problem)
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
            }

            Section {
                EmptyView()
            } footer: {
                Text("Peel stays pure Sphinx until you add a protocol. Removing a protocol unlinks your account and deletes its local chats, media, and credentials.")
            }
        }
        .phoneList(.grouped)
        .phoneFont(.row)
        .navigationTitle("Messaging Protocols")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func route(for id: MessagingProtocolID) -> YouRoute {
        switch id {
        case .signal: .signal
        case .nostr: .nostr
        }
    }

    @ViewBuilder
    private func protocolIcon(for id: MessagingProtocolID) -> some View {
        switch id {
        case .signal:
            SignalLogo(size: 28)
        case .nostr:
            NostrLogo(size: 28)
        }
    }

    private func brandColor(for id: MessagingProtocolID) -> Color {
        switch id {
        case .signal: SignalBrand.blue
        case .nostr: NostrBrand.purple
        }
    }

    private func add(_ id: MessagingProtocolID) {
        guard busy == nil else { return }
        busy = id
        problem = nil
        Task {
            do {
                try await model.enableProtocol(id)
                router.you.append(route(for: id))
            } catch {
                problem = PeelError.problem(error)
            }
            busy = nil
        }
    }

    private func remove(_ id: MessagingProtocolID) async {
        guard busy == nil else { return }
        busy = id
        problem = nil
        do {
            try await model.disableAndWipeProtocol(id)
        } catch {
            problem = PeelError.problem(error)
        }
        busy = nil
    }
}
