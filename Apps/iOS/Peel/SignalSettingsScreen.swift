import PeelCore
import PeelUI
import SwiftUI

/// You › Signal (iPhone Connections › Signal): shows Peel Home relay status,
/// linked Signal account, QR-code linking (with Open in Signal / Copy link),
/// and Unlink confirmation.
struct SignalSettingsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        let signal = model.signal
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
                            model.connectSignalFromHomeBox()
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
        .navigationTitle("Signal")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.boxes.links.map(\.url)) {
            model.connectSignalFromHomeBox()
        }
    }
}

/// Contact Details section on iPhone for merging a Peel contact with a Signal
/// contact, unmerging, and picking the Default app (*Peel*, *Signal*, or
/// *Reply via last app*).
struct SignalContactDetailsSection: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation

    @State private var problem: String?

    private var link: ContactLink? {
        model.contactLink(for: conversation.chat)
    }

    var body: some View {
        if !conversation.isTribe, !conversation.isSignalGroup, conversation.chat != model.agentChat {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                PhoneSectionHeader(String(localized: "Signal"))
                if let link {
                    mergedControls(link: link)
                } else if conversation.isSignal {
                    unmergedSignalControls
                } else {
                    unmergedSphinxControls
                }
                if let problem {
                    ProblemText(problem)
                }
            }
        }
    }

    @ViewBuilder
    private func mergedControls(link: ContactLink) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack(spacing: 8) {
                SignalLogo(size: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Merged with Signal")
                        .phoneFont(.row)
                    if let signalChatId = link.signalChatId {
                        Text(SignalChatID.identifier(from: signalChatId) ?? signalChatId)
                            .phoneFont(.secondary)
                            .foregroundStyle(Theme.tertiaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            HStack {
                Text("Default app")
                    .phoneFont(.row)
                Spacer()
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
            ConfirmInPlace(
                trigger: String(localized: "Unmerge Signal contact"),
                explanation: String(localized: "Peel and Signal messages will appear in separate chats again."),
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
    private var unmergedSphinxControls: some View {
        let candidates = model.signal.availableSignalContactsToMerge(in: model.conversations)
        if candidates.isEmpty {
            Text("No unmerged Signal contacts available to merge.")
                .phoneFont(.secondary)
                .foregroundStyle(Theme.tertiaryText)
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
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.peel(.outline, size: .touch))
        }
    }

    @ViewBuilder
    private var unmergedSignalControls: some View {
        let candidates = model.signal.availableSphinxContactsToMerge(
            in: model.conversations,
            excludingAgent: model.agentChat
        )
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(SignalChatID.identifier(from: conversation.chat) ?? conversation.chat)
                .phoneFont(.secondary)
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
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.peel(.outline, size: .touch))
            }
        }
    }
}
