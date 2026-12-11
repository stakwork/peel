import PeelAgent
import PeelCore
import PeelUI
import SwiftUI

/// Account › Connections › Signal: shows linked Signal account status, Peel Home
/// or local sidecar connection, QR-code linked-device pairing (reusing
/// `QRCodeTile`), and Unlink confirmation.
struct SignalSection: View {
    @Environment(AppModel.self) private var model
    @State private var unlinking = false

    var body: some View {
        let signal = model.signal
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
                                    model.connectSignalFromHomeBox()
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
        .task(id: model.boxes.links.map(\.url)) {
            model.connectSignalFromHomeBox()
        }
    }
}

/// Contact Details section for merging a Peel (Sphinx) contact with a Signal
/// contact, unmerging, and choosing the Default app (*Peel*, *Signal*, or
/// *Reply via last app*).
struct SignalContactSection: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    @State private var problem: String?
    @State private var unmerging = false

    private var link: ContactLink? {
        model.contactLink(for: conversation.chat)
    }

    var body: some View {
        if !conversation.isTribe, !conversation.isSignalGroup, conversation.chat != model.agentChat {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                SectionHeader(String(localized: "Signal"))
                if let link {
                    mergedBody(link: link)
                } else if conversation.isSignal {
                    unmergedSignalBody
                } else {
                    unmergedSphinxBody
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

    @ViewBuilder
    private func mergedBody(link: ContactLink) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SignalLogo(size: 16)
                Text("Merged with Signal")
                    .font(Theme.font(13, .medium))
            }
            if let signalChatId = link.signalChatId {
                Text(SignalChatID.identifier(from: signalChatId) ?? signalChatId)
                    .font(Theme.font(11).monospaced())
                    .foregroundStyle(Theme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Default app")
                    .font(Theme.font(12, .medium))
                    .foregroundStyle(Theme.secondaryText)
                Picker("Default app", selection: Binding(
                    get: { link.defaultTransport },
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
                    ForEach(DefaultTransport.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            InlineConfirm(
                trigger: String(localized: "Unmerge"),
                prompt: String(localized: "Unmerge Signal contact?"),
                explanation: String(localized: "Peel and Signal messages will appear in separate chats again."),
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
    private var unmergedSphinxBody: some View {
        let candidates = model.signal.availableSignalContactsToMerge(in: model.conversations)
        if candidates.isEmpty {
            Text("No unmerged Signal contacts available to merge.")
                .font(Theme.font(12))
                .foregroundStyle(Theme.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Menu {
                ForEach(candidates) { candidate in
                    Button(candidate.name) {
                        problem = nil
                        Task {
                            do {
                                _ = try await model.mergeContact(
                                    sphinxPubkey: conversation.chat,
                                    signalChatId: candidate.chat
                                )
                            } catch {
                                problem = PeelError.problem(error)
                            }
                        }
                    }
                }
            } label: {
                Label("Merge with Signal contact…", systemImage: "arrow.triangle.merge")
            }
            .buttonStyle(.peel(.outline))
        }
    }

    @ViewBuilder
    private var unmergedSignalBody: some View {
        let candidates = model.signal.availableSphinxContactsToMerge(
            in: model.conversations,
            excludingAgent: model.agentChat
        )
        VStack(alignment: .leading, spacing: 8) {
            Text(SignalChatID.identifier(from: conversation.chat) ?? conversation.chat)
                .font(Theme.font(11).monospaced())
                .foregroundStyle(Theme.tertiaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            if !candidates.isEmpty {
                Menu {
                    ForEach(candidates) { candidate in
                        Button(candidate.name) {
                            problem = nil
                            Task {
                                do {
                                    _ = try await model.mergeContact(
                                        sphinxPubkey: candidate.chat,
                                        signalChatId: conversation.chat
                                    )
                                } catch {
                                    problem = PeelError.problem(error)
                                }
                            }
                        }
                    }
                } label: {
                    Label("Merge with Peel contact…", systemImage: "arrow.triangle.merge")
                }
                .buttonStyle(.peel(.outline))
            }
        }
    }
}
