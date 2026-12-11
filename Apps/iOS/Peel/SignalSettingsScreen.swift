import PeelCore
import PeelSignal
import PeelUI
import SwiftUI

/// You › Signal (iPhone Connections › Signal): shows Peel Home relay status,
/// linked Signal account, QR-code linking (with Open in Signal / Copy link),
/// and Unlink confirmation.
struct SignalSettingsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var signal: SignalStore?

    var body: some View {
        Group {
            if let signal {
                List {
            Section {
                HStack(spacing: 12) {
                    SignalLogo(size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        if signal.isLinked {
                            Text(signal.status.account ?? String(localized: "Linked"))
                                .phoneFont(.row)
                            Text("Connected via \(signal.source.label)")
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        } else if signal.linking {
                            Text("Waiting for Signal scan…")
                                .phoneFont(.row)
                            Text("Relay: \(signal.source.label)")
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        } else {
                            Text(signal.source.isConnected ? String(localized: "Not linked") : String(localized: "Peel Home not connected"))
                                .phoneFont(.row)
                            Text(signal.source.isConnected
                                 ? String(localized: "Relay: \(signal.source.label)")
                                 : String(localized: "Link your Peel Home box in You to use Signal on iPhone."))
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                PhoneSectionHeader(String(localized: "Account"))
            }
            .phoneRows(.grouped)
            .environment(\.surface, .raised)

            if let uri = signal.linkingURI {
                Section {
                    VStack(spacing: Theme.Space.md) {
                        QRCodeTile(text: uri, label: String(localized: "Signal linked-device QR code"), size: 200)
                        Text("Open Signal → Settings → Linked Devices → Link New Device and scan this QR code, or open it directly in Signal.")
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.secondaryText)
                            .multilineTextAlignment(.center)
                        if let url = URL(string: uri) {
                            Button("Open in Signal") { openURL(url) }
                                .buttonStyle(.peel(.primary, size: .touch))
                        }
                        Button("Copy link URI") {
                            Clipboard.copy(uri)
                            CopyFeedback.announce()
                        }
                        .buttonStyle(.peel(.outline, size: .touch))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Space.sm)
                } header: {
                    PhoneSectionHeader(String(localized: "Link device"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
            }

            if let problem = signal.problem {
                Section {
                    ProblemText(problem)
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
            }

            Section {
                if signal.isLinked {
                    Button("Refresh status") {
                        Task { await signal.refreshStatus() }
                    }
                    .disabled(signal.working)
                    ConfirmInPlace(
                        trigger: String(localized: "Unlink Signal"),
                        explanation: String(localized: "Peel stops sending and receiving Signal messages until you link again."),
                        confirm: String(localized: "Unlink")
                    ) {
                        await signal.unlink()
                    }
                } else if signal.linking {
                    Button("Cancel linking", role: .cancel) {
                        signal.cancelLinking()
                    }
                } else {
                    Button("Link Signal") {
                        Task {
                            await model.connectProtocolFromHomeBox(.signal)
                            await signal.startLinking(deviceName: "Peel")
                        }
                    }
                    .disabled(signal.working || !signal.source.isConnected)
                }
            }
            .phoneRows(.grouped)
            .environment(\.surface, .raised)
        }
        .phoneList(.grouped)
        .phoneFont(.row)
            } else {
                ContentUnavailableView(
                    String(localized: "Signal is not enabled"),
                    systemImage: "bubble.left.and.text.bubble.right",
                    description: Text("Add Signal in Profile to link your account.")
                )
            }
        }
        .navigationTitle("Signal")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.enabledProtocols) {
            signal = await model.activeSignalStore()
            await model.connectProtocolFromHomeBox(.signal)
        }
        .task(id: model.boxes.links.map(\.url)) {
            await model.connectProtocolFromHomeBox(.signal)
            signal = await model.activeSignalStore()
        }
    }
}

/// Contact Details section on iPhone for merging contacts across Peel (Sphinx),
/// Nostr, and Signal, unmerging, picking the Default app (*Peel*, *Nostr*,
/// *Signal* when linked, or *Reply via last app*), and leaving NIP-29 groups.
struct SignalContactDetailsSection: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    @State private var problem: String?

    private var link: ContactLink? {
        model.contactLink(for: conversation.chat)
    }

    var body: some View {
        if model.showsContactTransportControls(for: conversation) {
            if conversation.isNostrNip29 {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    PhoneSectionHeader(String(localized: "Nostr Group"))
                    if let parts = NostrChatID.nip29Parts(from: conversation.chat) {
                        Text("\(parts.relayHost)/\(parts.groupId)")
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    ConfirmInPlace(
                        trigger: String(localized: "Leave group"),
                        explanation: String(localized: "Peel will publish a NIP-29 leave request for this relay group."),
                        confirm: String(localized: "Leave")
                    ) {
                        _ = await model.leaveNostrGroup(conversation.chat)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    PhoneSectionHeader(String(localized: "Linked apps"))
                    if let link {
                        mergedControls(link: link)
                    } else {
                        unmergedControls
                    }
                    if let problem {
                        ProblemText(problem)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mergedControls(link: ContactLink) -> some View {
        let modes = model.availableDefaultTransports(for: link)
        let moreCandidates = model.availableContactsToMerge(for: conversation.chat)
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 8) {
                if let sphinx = link.sphinxPubkey {
                    linkedRow(transport: .sphinx, detail: sphinx)
                }
                if let nostrChatId = link.nostrChatId {
                    linkedRow(transport: .nostr, detail: NostrChatID.pubkey(from: nostrChatId) ?? nostrChatId)
                }
                if let signalChatId = link.signalChatId {
                    linkedRow(transport: .signal, detail: SignalChatID.identifier(from: signalChatId) ?? signalChatId)
                }
            }
            HStack {
                Text("Default app")
                    .phoneFont(.row)
                Spacer()
                Picker("Default app", selection: Binding(
                    get: { modes.contains(link.defaultTransport) ? link.defaultTransport : .lastUsed },
                    set: { next in
                        problem = nil
                        Task {
                            do {
                                _ = try await model.setDefaultTransport(next, for: link.unifiedId)
                            } catch {
                                problem = PeelError.problem(error)
                            }
                        }
                    }
                )) {
                    ForEach(modes, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            if !moreCandidates.isEmpty {
                mergeMenu(candidates: moreCandidates, label: String(localized: "Merge with another app…"))
            }
            ConfirmInPlace(
                trigger: String(localized: "Unmerge linked contacts"),
                explanation: String(localized: "Messages from each app will appear in separate chats again."),
                confirm: String(localized: "Unmerge")
            ) {
                problem = nil
                do {
                    try await model.unmergeContact(unifiedId: link.unifiedId)
                } catch {
                    problem = PeelError.problem(error)
                }
            }
        }
        .padding(Theme.Space.md)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    @ViewBuilder
    private var unmergedControls: some View {
        let candidates = model.availableContactsToMerge(for: conversation.chat)
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if conversation.isSignal {
                linkedRow(transport: .signal, detail: SignalChatID.identifier(from: conversation.chat) ?? conversation.chat)
            } else if conversation.isNostr {
                linkedRow(transport: .nostr, detail: NostrChatID.pubkey(from: conversation.chat) ?? conversation.chat)
            }
            if candidates.isEmpty {
                Text("No unmerged contacts on other apps available to merge.")
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.tertiaryText)
            } else {
                mergeMenu(candidates: candidates, label: String(localized: "Merge with another app…"))
            }
        }
    }

    @ViewBuilder
    private func linkedRow(transport: MessageTransport, detail: String) -> some View {
        HStack(spacing: 8) {
            switch transport {
            case .sphinx:
                Image(systemName: "bolt.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 18, height: 18)
            case .signal:
                SignalLogo(size: 18)
            case .nostr:
                NostrLogo(size: 18)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(transportName(transport))
                    .phoneFont(.row)
                Text(detail)
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private func mergeMenu(candidates: [Conversation], label: String) -> some View {
        Menu {
            ForEach(candidates) { candidate in
                Button("\(candidate.name) (\(transportName(candidate.messageTransport)))") {
                    problem = nil
                    Task {
                        do {
                            _ = try await model.mergeContacts(conversation.chat, with: candidate.chat)
                        } catch {
                            problem = PeelError.problem(error)
                        }
                    }
                }
            }
        } label: {
            Label(label, systemImage: "arrow.triangle.merge")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.peel(.outline, size: .touch))
    }

    private func transportName(_ transport: MessageTransport) -> String {
        switch transport {
        case .sphinx: return String(localized: "Peel")
        case .signal: return String(localized: "Signal")
        case .nostr: return String(localized: "Nostr")
        }
    }
}
