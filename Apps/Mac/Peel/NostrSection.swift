import PeelAgent
import PeelCore
import PeelNostr
import PeelUI
import SwiftUI

/// Account › Connections › Nostr: sign in with `nsec` / 12-word seed, NIP-46
/// Nostr Connect (`bunker://` URI or QR), or generate a new key; shows `npub`
/// (copy/QR), relay & Blossom server settings, NIP-29 relay group browse/join,
/// Sync now, and Sign out.
struct NostrSection: View {
    @Environment(AppModel.self) private var model

    @State private var nostr: NostrStore?
    @State private var authTab: AuthTab = .key
    @State private var keyInput = ""
    @State private var bunkerURI = ""
    @State private var showQR = false
    @State private var relaysText = ""
    @State private var blossomText = ""
    @State private var nip29Relay = ""
    @State private var inviteCode = ""
    @State private var signingOut = false

    private enum AuthTab: String, CaseIterable, Identifiable {
        case key = "Key / Seed"
        case bunker = "NIP-46 Connect"
        var id: String { rawValue }
    }

    var body: some View {
        Group {
            if let nostr {
                SettingsSection(String(localized: "Nostr")) {
            Fact(String(localized: "Status")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        NostrLogo(size: 18)
                        if nostr.isConnected {
                            Text(shortNpub(nostr.status.npub) ?? String(localized: "Signed in"))
                                .font(Theme.font(13, .medium).monospaced())
                            ConnectedLabel()
                            if let mode = nostr.status.mode, !mode.isEmpty {
                                Text(mode == "nip46" ? "NIP-46" : "Local key")
                                    .font(Theme.font(11))
                                    .foregroundStyle(Theme.tertiaryText)
                            }
                        } else if nostr.connectingBunker {
                            Text("Waiting for NIP-46 signer approval…")
                                .muted()
                        } else if nostr.source.isConnected {
                            Text("Not signed in")
                                .muted()
                        } else {
                            Text("Not connected to Peel Home")
                                .muted()
                        }
                    }

                    if nostr.source.isConnected {
                        Text("Relay: \(nostr.source.label)")
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.tertiaryText)
                    } else {
                        Text("Link a Peel Home box below to use your Nostr account across Mac, iPhone, and Android.")
                            .muted()
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if nostr.isConnected {
                        connectedDetails(nostr)
                    } else {
                        signInControls(nostr)
                    }

                    if let problem = nostr.problem {
                        Text(problem)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.attention)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } trailing: {
                EmptyView()
            }

            if nostr.isConnected {
                configSection(nostr)
                nip29Section(nostr)
            }
        }
        .onChange(of: nostr.status.relays, initial: true) { _, relays in
            if relaysText.isEmpty || !relays.isEmpty {
                relaysText = relays.joined(separator: "\n")
            }
        }
        .onChange(of: nostr.status.blossomServers, initial: true) { _, servers in
            if blossomText.isEmpty || !servers.isEmpty {
                blossomText = servers.joined(separator: "\n")
            }
        }
            }
        }
        .task(id: model.enabledProtocols) {
            nostr = await model.activeNostrStore()
            await model.connectProtocolFromHomeBox(.nostr)
        }
        .task(id: model.boxes.links.map(\.url)) {
            await model.connectProtocolFromHomeBox(.nostr)
            nostr = await model.activeNostrStore()
        }
    }

    @ViewBuilder
    private func connectedDetails(_ nostr: NostrStore) -> some View {
        if let npub = nostr.status.npub, !npub.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(npub)
                        .font(Theme.font(11).monospaced())
                        .foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button("Copy npub") {
                        Clipboard.copy(npub)
                        CopyFeedback.announce()
                    }
                    .buttonStyle(.peel(.outline))
                    Button(showQR ? "Hide QR" : "Show QR") {
                        showQR.toggle()
                    }
                    .buttonStyle(.peel(.outline))
                }
                if showQR {
                    QRCodeTile(text: npub, label: String(localized: "Nostr npub QR code"), size: 168)
                        .padding(.top, 2)
                }
            }
        }

        HStack(spacing: 8) {
            if !signingOut {
                Button("Sync now") {
                    Task { await nostr.syncNow() }
                }
                .buttonStyle(.peel(.outline))
                .disabled(nostr.working)
            }
            InlineConfirm(
                trigger: String(localized: "Sign out"),
                prompt: String(localized: "Sign out of Nostr?"),
                explanation: String(localized: "Peel stops sending and receiving Nostr messages until you sign in again."),
                confirm: String(localized: "Sign out"),
                alignment: .leading,
                confirming: $signingOut
            ) {
                await nostr.logout()
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func signInControls(_ nostr: NostrStore) -> some View {
        Picker("Sign-in method", selection: $authTab) {
            ForEach(AuthTab.allCases) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 280)

        switch authTab {
        case .key:
            VStack(alignment: .leading, spacing: 8) {
                SecureField("nsec1… or 12-word seed phrase", text: $keyInput)
                    .textFieldStyle(.roundedBorder)
                    .disabled(nostr.working || !nostr.source.isConnected)
                HStack(spacing: 8) {
                    Button("Sign in") {
                        let raw = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            await model.connectProtocolFromHomeBox(.nostr)
                            let ok = await submitKey(raw, to: nostr)
                            if ok { keyInput = "" }
                        }
                    }
                    .buttonStyle(.peel(.primary))
                    .disabled(nostr.working || !nostr.source.isConnected || keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Generate new key") {
                        Task {
                            await model.connectProtocolFromHomeBox(.nostr)
                            _ = await nostr.signInWithKey(generate: true)
                        }
                    }
                    .buttonStyle(.peel(.outline))
                    .disabled(nostr.working || !nostr.source.isConnected)
                }
            }

        case .bunker:
            VStack(alignment: .leading, spacing: 8) {
                if let uri = nostr.bunkerConnectURI {
                    QRCodeTile(text: uri, label: String(localized: "NIP-46 Nostr Connect QR code"), size: 176)
                    Text("Scan this code in your Nostr signer (Amber, nsec.app, Primal) to approve Peel.")
                        .font(Theme.font(12))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button("Copy URI") {
                            Clipboard.copy(uri)
                            CopyFeedback.announce()
                        }
                        .buttonStyle(.peel(.outline))
                        Button("Cancel") { nostr.cancelBunkerQR() }
                            .buttonStyle(.peel(.outline))
                    }
                } else {
                    TextField("bunker://…", text: $bunkerURI)
                        .textFieldStyle(.roundedBorder)
                        .disabled(nostr.working || !nostr.source.isConnected)
                    HStack(spacing: 8) {
                        Button("Connect bunker") {
                            let uri = bunkerURI
                            Task {
                                await model.connectProtocolFromHomeBox(.nostr)
                                let ok = await nostr.signInWithBunker(uri: uri)
                                if ok { bunkerURI = "" }
                            }
                        }
                        .buttonStyle(.peel(.primary))
                        .disabled(nostr.working || !nostr.source.isConnected || bunkerURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Show QR code") {
                            Task {
                                await model.connectProtocolFromHomeBox(.nostr)
                                await nostr.startBunkerQR(name: "Peel Mac")
                            }
                        }
                        .buttonStyle(.peel(.outline))
                        .disabled(nostr.working || !nostr.source.isConnected)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func configSection(_ nostr: NostrStore) -> some View {
        Fact(String(localized: "Relays & Media")) {
            VStack(alignment: .leading, spacing: 8) {
                Text("DM & messaging relays (one wss:// URL per line)")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.secondaryText)
                TextEditor(text: $relaysText)
                    .font(Theme.font(12).monospaced())
                    .frame(height: 64)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.inputBorder))

                Text("Blossom media servers (one https:// URL per line)")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.secondaryText)
                TextEditor(text: $blossomText)
                    .font(Theme.font(12).monospaced())
                    .frame(height: 48)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.inputBorder))

                Button("Save settings") {
                    let relays = parseLines(relaysText)
                    let servers = parseLines(blossomText)
                    Task {
                        _ = await nostr.updateConfig(relays: relays, blossomServers: servers)
                    }
                }
                .buttonStyle(.peel(.outline))
                .disabled(nostr.working)
            }
        } trailing: {
            EmptyView()
        }
    }

    @ViewBuilder
    private func nip29Section(_ nostr: NostrStore) -> some View {
        Fact(String(localized: "NIP-29 Groups")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TextField("wss://groups.0xchat.com", text: $nip29Relay)
                        .textFieldStyle(.roundedBorder)
                    Button(nostr.browsingGroups ? "Browsing…" : "Browse") {
                        let relay = nip29Relay
                        Task { await nostr.browseNip29Groups(relay: relay) }
                    }
                    .buttonStyle(.peel(.outline))
                    .disabled(nostr.browsingGroups || nip29Relay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !nostr.discoveredGroups.isEmpty {
                    TextField("Invite code (optional, for closed groups)", text: $inviteCode)
                        .textFieldStyle(.roundedBorder)
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(nostr.discoveredGroups) { group in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.name)
                                        .font(Theme.font(13, .medium))
                                    if let about = group.about, !about.isEmpty {
                                        Text(about)
                                            .font(Theme.font(11))
                                            .foregroundStyle(Theme.secondaryText)
                                            .lineLimit(2)
                                    }
                                    Text(group.groupId)
                                        .font(Theme.font(10).monospaced())
                                        .foregroundStyle(Theme.tertiaryText)
                                }
                                Spacer(minLength: 8)
                                Button("Join") {
                                    Task {
                                        if let joined = await nostr.joinNip29Group(
                                            relay: group.relay,
                                            groupId: group.groupId,
                                            inviteCode: inviteCode,
                                            name: group.name
                                        ) {
                                            model.destination = .chat(joined.chatId)
                                        }
                                    }
                                }
                                .buttonStyle(.peel(.outline))
                                .disabled(nostr.working)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
        } trailing: {
            EmptyView()
        }
    }

    private func submitKey(_ raw: String, to nostr: NostrStore) async -> Bool {
        if raw.lowercased().hasPrefix("nsec1") {
            return await nostr.signInWithKey(nsec: raw)
        }
        if NostrChatID.isValidHex64(raw.lowercased()) {
            return await nostr.signInWithKey(hex: raw.lowercased())
        }
        if raw.split(whereSeparator: \.isWhitespace).count >= 12 {
            return await nostr.signInWithKey(mnemonic: raw)
        }
        return await nostr.signInWithKey(nsec: raw)
    }

    private func parseLines(_ text: String) -> [String] {
        text.split(whereSeparator: { $0.isNewline || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func shortNpub(_ npub: String?) -> String? {
        guard let npub, !npub.isEmpty else { return nil }
        guard npub.count > 22 else { return npub }
        return "\(npub.prefix(12))…\(npub.suffix(8))"
    }
}
