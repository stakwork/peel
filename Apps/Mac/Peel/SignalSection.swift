import PeelAgent
import PeelCore
import PeelSignal
import PeelUI
import SwiftUI

/// Account › Connections › Signal: shows linked Signal account status, Peel Home
/// or local sidecar connection, QR-code linked-device pairing (reusing
/// `QRCodeTile`), and Unlink confirmation.
struct SignalSection: View {
    @Environment(AppModel.self) private var model
    @State private var signal: SignalStore?
    @State private var unlinking = false

    var body: some View {
        Group {
            if let signal {
                SettingsSection(String(localized: "Signal")) {
            Fact(String(localized: "Status")) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        SignalLogo(size: 18)
                        if signal.isLinked {
                            Text(signal.status.account ?? String(localized: "Linked"))
                                .font(Theme.font(13, .medium))
                            ConnectedLabel()
                        } else if signal.linking {
                            Text("Waiting for Signal phone scan…")
                                .muted()
                        } else if signal.source.isConnected {
                            Text("Not linked")
                                .muted()
                        } else {
                            Text("Not connected to Peel Home")
                                .muted()
                        }
                    }
                    if signal.source.isConnected {
                        Text("Relay: \(signal.source.label)")
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.tertiaryText)
                    } else {
                        Text("Link a Peel Home box below to connect your Signal account across Mac, iPhone, and Android.")
                            .muted()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let uri = signal.linkingURI {
                        VStack(alignment: .leading, spacing: 8) {
                            QRCodeTile(text: uri, label: String(localized: "Signal linked-device QR code"), size: 176)
                            Text("On your phone, open Signal → Settings → Linked Devices → Link New Device and scan this code.")
                                .font(Theme.font(12))
                                .foregroundStyle(Theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 4)
                    }
                    if let problem = signal.problem {
                        Text(problem)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.attention)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        if signal.isLinked {
                            if !unlinking {
                                Button("Refresh") {
                                    Task { await signal.refreshStatus() }
                                }
                                .buttonStyle(.peel(.outline))
                                .disabled(signal.working)
                            }
                            InlineConfirm(
                                trigger: String(localized: "Unlink Signal"),
                                prompt: String(localized: "Unlink Signal from Peel?"),
                                explanation: String(localized: "Peel stops sending and receiving Signal messages until you scan the QR code again."),
                                confirm: String(localized: "Unlink"),
                                alignment: .leading,
                                confirming: $unlinking
                            ) {
                                await signal.unlink()
                            }
                        } else if signal.linking {
                            Button("Cancel") { signal.cancelLinking() }
                                .buttonStyle(.peel(.outline))
                        } else {
                            Button("Link Signal") {
                                Task {
                                    await model.connectProtocolFromHomeBox(.signal)
                                    await signal.startLinking(deviceName: "Peel Mac")
                                }
                            }
                            .buttonStyle(.peel(.primary))
                            .disabled(signal.working || !signal.source.isConnected)
                        }
                    }
                    .padding(.top, 2)
                }
            } trailing: {
                EmptyView()
            }
        }
            }
        }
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

/// Contact Details section for merging contacts across Peel (Sphinx), Nostr,
/// and Signal, unmerging, choosing the Default app (*Peel*, *Nostr*, *Signal*
/// when linked, or *Reply via last app*), and leaving NIP-29 relay groups.
struct SignalContactSection: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    @State private var problem: String?
    @State private var unmerging = false
    @State private var leavingGroup = false

    private var link: ContactLink? {
        model.contactLink(for: conversation.chat)
    }

    var body: some View {
        if model.showsContactTransportControls(for: conversation) {
            if conversation.isNostrNip29 {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    SectionHeader(String(localized: "Nostr Group"))
                    if let parts = NostrChatID.nip29Parts(from: conversation.chat) {
                        Text("\(parts.relayHost)/\(parts.groupId)")
                            .font(Theme.font(11).monospaced())
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    InlineConfirm(
                        trigger: String(localized: "Leave group"),
                        prompt: String(localized: "Leave \(conversation.name)?"),
                        explanation: String(localized: "Peel will publish a NIP-29 leave request for this relay group."),
                        confirm: String(localized: "Leave"),
                        alignment: .leading,
                        confirming: $leavingGroup
                    ) {
                        _ = await model.leaveNostrGroup(conversation.chat)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    SectionHeader(String(localized: "Linked apps"))
                    if let link {
                        mergedBody(link: link)
                    } else {
                        unmergedBody
                    }
                    if let problem {
                        Text(problem)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.attention)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mergedBody(link: ContactLink) -> some View {
        let modes = model.availableDefaultTransports(for: link)
        let moreCandidates = model.availableContactsToMerge(for: conversation.chat)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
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

            VStack(alignment: .leading, spacing: 4) {
                Text("Default app")
                    .font(Theme.font(12, .medium))
                    .foregroundStyle(Theme.secondaryText)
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

            InlineConfirm(
                trigger: String(localized: "Unmerge"),
                prompt: String(localized: "Unmerge linked contacts?"),
                explanation: String(localized: "Messages from each app will appear in separate chats again."),
                confirm: String(localized: "Unmerge"),
                alignment: .leading,
                confirming: $unmerging
            ) {
                problem = nil
                do {
                    try await model.unmergeContact(unifiedId: link.unifiedId)
                } catch {
                    problem = PeelError.problem(error)
                }
            }
        }
    }

    @ViewBuilder
    private var unmergedBody: some View {
        let candidates = model.availableContactsToMerge(for: conversation.chat)
        VStack(alignment: .leading, spacing: 8) {
            if conversation.isSignal {
                linkedRow(transport: .signal, detail: SignalChatID.identifier(from: conversation.chat) ?? conversation.chat)
            } else if conversation.isNostr {
                linkedRow(transport: .nostr, detail: NostrChatID.pubkey(from: conversation.chat) ?? conversation.chat)
            }
            if candidates.isEmpty {
                Text("No unmerged contacts on other apps available to merge.")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                mergeMenu(candidates: candidates, label: String(localized: "Merge with another app…"))
            }
        }
    }

    @ViewBuilder
    private func linkedRow(transport: MessageTransport, detail: String) -> some View {
        HStack(spacing: 6) {
            switch transport {
            case .sphinx:
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 16, height: 16)
            case .signal:
                SignalLogo(size: 16)
            case .nostr:
                NostrLogo(size: 16)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(transportName(transport))
                    .font(Theme.font(12, .medium))
                Text(detail)
                    .font(Theme.font(11).monospaced())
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
        }
        .buttonStyle(.peel(.outline))
    }

    private func transportName(_ transport: MessageTransport) -> String {
        switch transport {
        case .sphinx: return String(localized: "Peel")
        case .signal: return String(localized: "Signal")
        case .nostr: return String(localized: "Nostr")
        }
    }
}
