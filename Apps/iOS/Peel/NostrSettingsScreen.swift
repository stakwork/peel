import PeelCore
import PeelNostr
import PeelUI
import SwiftUI

/// You › Connections › Nostr (iPhone): sign in with `nsec` / 12-word seed,
/// NIP-46 Nostr Connect (`bunker://` URI or QR), or generate a new key; shows
/// `npub` (copy/QR), relay & Blossom server settings, NIP-29 relay group
/// browse/join, Sync now, and Sign out.
struct NostrSettingsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    @State private var nostr: NostrStore?
    @State private var keyInput = ""
    @State private var bunkerURI = ""
    @State private var showQR = false
    @State private var relaysText = ""
    @State private var blossomText = ""
    @State private var nip29Relay = ""
    @State private var inviteCode = ""

    var body: some View {
        Group {
            if let nostr {
                List {
            Section {
                HStack(spacing: 12) {
                    NostrLogo(size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        if nostr.isConnected {
                            Text(shortNpub(nostr.status.npub) ?? String(localized: "Signed in"))
                                .phoneFont(.row)
                            Text("Connected via \(nostr.source.label)")
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        } else if nostr.connectingBunker {
                            Text("Waiting for NIP-46 signer…")
                                .phoneFont(.row)
                            Text("Relay: \(nostr.source.label)")
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        } else {
                            Text(nostr.source.isConnected ? String(localized: "Not signed in") : String(localized: "Peel Home not connected"))
                                .phoneFont(.row)
                            Text(nostr.source.isConnected
                                 ? String(localized: "Relay: \(nostr.source.label)")
                                 : String(localized: "Link your Peel Home box in You to use Nostr on iPhone."))
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        }
                    }
                }
                .padding(.vertical, 4)

                if nostr.isConnected, let npub = nostr.status.npub, !npub.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text(npub)
                            .font(.caption.monospaced())
                            .foregroundStyle(Theme.secondaryText)
                            .lineLimit(2)
                        HStack(spacing: Theme.Space.sm) {
                            Button("Copy npub") {
                                Clipboard.copy(npub)
                                CopyFeedback.announce()
                            }
                            .buttonStyle(.peel(.outline, size: .touch))
                            Button(showQR ? "Hide QR" : "Show QR") {
                                showQR.toggle()
                            }
                            .buttonStyle(.peel(.outline, size: .touch))
                        }
                        if showQR {
                            QRCodeTile(text: npub, label: String(localized: "Nostr npub QR code"), size: 192)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 4)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                PhoneSectionHeader(String(localized: "Account"))
            }
            .phoneRows(.grouped)
            .environment(\.surface, .raised)

            if let problem = nostr.problem {
                Section {
                    ProblemText(problem)
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
            }

            if !nostr.isConnected {
                signInSections(nostr)
            } else {
                connectedSections(nostr)
            }
        }
        .phoneList(.grouped)
        .phoneFont(.row)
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
            } else {
                ContentUnavailableView(
                    String(localized: "Nostr is not enabled"),
                    systemImage: "bolt.horizontal.circle",
                    description: Text("Add Nostr in Profile to sign in.")
                )
            }
        }
        .navigationTitle("Nostr")
        .navigationBarTitleDisplayMode(.inline)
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
    private func signInSections(_ nostr: NostrStore) -> some View {
        Section {
            SecureField("nsec1… or 12-word seed phrase", text: $keyInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(nostr.working || !nostr.source.isConnected)
            Button("Sign in with key or seed") {
                let raw = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                Task {
                    await model.connectProtocolFromHomeBox(.nostr)
                    let ok = await submitKey(raw, to: nostr)
                    if ok { keyInput = "" }
                }
            }
            .disabled(nostr.working || !nostr.source.isConnected || keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Generate new Nostr key") {
                Task {
                    await model.connectProtocolFromHomeBox(.nostr)
                    _ = await nostr.signInWithKey(generate: true)
                }
            }
            .disabled(nostr.working || !nostr.source.isConnected)
        } header: {
            PhoneSectionHeader(String(localized: "Key or seed"))
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)

        Section {
            if let uri = nostr.bunkerConnectURI {
                VStack(spacing: Theme.Space.md) {
                    QRCodeTile(text: uri, label: String(localized: "NIP-46 Nostr Connect QR code"), size: 200)
                    Text("Scan in your Nostr signer or open directly to approve Peel.")
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                        .multilineTextAlignment(.center)
                    if let url = URL(string: uri) {
                        Button("Open in signer") { openURL(url) }
                            .buttonStyle(.peel(.primary, size: .touch))
                    }
                    Button("Copy connect URI") {
                        Clipboard.copy(uri)
                        CopyFeedback.announce()
                    }
                    .buttonStyle(.peel(.outline, size: .touch))
                    Button("Cancel", role: .cancel) {
                        nostr.cancelBunkerQR()
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.sm)
            } else {
                TextField("bunker://…", text: $bunkerURI)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(nostr.working || !nostr.source.isConnected)
                Button("Connect bunker URI") {
                    let uri = bunkerURI
                    Task {
                        await model.connectProtocolFromHomeBox(.nostr)
                        let ok = await nostr.signInWithBunker(uri: uri)
                        if ok { bunkerURI = "" }
                    }
                }
                .disabled(nostr.working || !nostr.source.isConnected || bunkerURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Show NIP-46 QR code") {
                    Task {
                        await model.connectProtocolFromHomeBox(.nostr)
                        await nostr.startBunkerQR(name: "Peel")
                    }
                }
                .disabled(nostr.working || !nostr.source.isConnected)
            }
        } header: {
            PhoneSectionHeader(String(localized: "NIP-46 Nostr Connect"))
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)
    }

    @ViewBuilder
    private func connectedSections(_ nostr: NostrStore) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text("Relays (one wss:// URL per line)")
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.secondaryText)
                TextEditor(text: $relaysText)
                    .font(.caption.monospaced())
                    .frame(height: 76)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("Blossom servers (one https:// URL per line)")
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.secondaryText)
                TextEditor(text: $blossomText)
                    .font(.caption.monospaced())
                    .frame(height: 56)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            Button("Save relay & Blossom settings") {
                let relays = parseLines(relaysText)
                let servers = parseLines(blossomText)
                Task {
                    _ = await nostr.updateConfig(relays: relays, blossomServers: servers)
                }
            }
            .disabled(nostr.working)
        } header: {
            PhoneSectionHeader(String(localized: "Relays & Media"))
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)

        Section {
            TextField("wss://groups.0xchat.com", text: $nip29Relay)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(nostr.browsingGroups ? "Browsing…" : "Browse NIP-29 groups") {
                let relay = nip29Relay
                Task { await nostr.browseNip29Groups(relay: relay) }
            }
            .disabled(nostr.browsingGroups || nip29Relay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if !nostr.discoveredGroups.isEmpty {
                TextField("Invite code (optional)", text: $inviteCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                ForEach(nostr.discoveredGroups) { group in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name)
                                .phoneFont(.row)
                            if let about = group.about, !about.isEmpty {
                                Text(about)
                                    .phoneFont(.secondary)
                                    .foregroundStyle(Theme.secondaryText)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        Button("Join") {
                            Task {
                                _ = await nostr.joinNip29Group(
                                    relay: group.relay,
                                    groupId: group.groupId,
                                    inviteCode: inviteCode,
                                    name: group.name
                                )
                            }
                        }
                        .buttonStyle(.peel(.outline, size: .touch))
                        .disabled(nostr.working)
                    }
                }
            }
        } header: {
            PhoneSectionHeader(String(localized: "NIP-29 Groups"))
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)

        Section {
            Button("Sync now") {
                Task { await nostr.syncNow() }
            }
            .disabled(nostr.working)
            ConfirmInPlace(
                trigger: String(localized: "Sign out of Nostr"),
                explanation: String(localized: "Peel stops sending and receiving Nostr messages until you sign in again."),
                confirm: String(localized: "Sign out")
            ) {
                await nostr.logout()
            }
        }
        .phoneRows(.grouped)
        .environment(\.surface, .raised)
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
