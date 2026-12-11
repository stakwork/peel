import PeelCore
import PeelUI
import SwiftUI

/// You (docs/design/iphone.md, screen 7): you in one card (photo, name,
/// balance, the code button for `ContactSheet`); until the words are checked,
/// `BackupCard`; then Security, Agent, Apps (with Stadeum servers, whose
/// link states stay inline), Payments, Media and Help; then Forget,
/// the only red. Every change is an `AppModel` operation, as on the Mac's
/// `AccountView`.
struct YouTab: View {
    @Environment(AppModel.self) private var model
    @Environment(PhoneRouter.self) private var router
    @State private var editingName = false
    @State private var showingCode = false
    /// Set when the three-word check passes: You shows `WordsCheckedNote`
    /// once, for a few seconds, and never again.
    @State private var justChecked = false
    @AppStorage(VoiceModeSetting.key) private var voiceModeOn = VoiceModeSetting.defaultValue
    /// What this phone unlocks with, if anything: a system query, made once.
    @State private var biometryName: String?

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.you) {
            List {
                if justChecked {
                    Section { WordsCheckedNote() }
                        .phoneRows(.grouped)
                        .environment(\.surface, .raised)
                        .task {
                            try? await Task.sleep(for: .seconds(4))
                            withAnimation(.easeOut(duration: 0.2)) { justChecked = false }
                        }
                }
                Section {
                    IdentityCard(editName: { editingName = true }, showCode: { showingCode = true })
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                if !model.wordsConfirmed {
                    Section { BackupCard() }
                        .listRowBackground(Theme.attention.opacity(0.12))
                }
                Section {
                    NavigationLink(value: YouRoute.words) {
                        if model.wordsConfirmed {
                            Text("Recovery words")
                        } else {
                            LabeledContent {
                                Text("Not backed up").foregroundStyle(Theme.attention)
                            } label: {
                                Text("Back up account")
                            }
                        }
                    }
                    if model.profile?.requiresPIN == true {
                        NavigationLink("Change PIN", value: YouRoute.changePIN)
                        if let biometryName { BiometricsRow(name: biometryName) }
                        PINTimeoutRow()
                    }
                } header: {
                    PhoneSectionHeader(String(localized: "Security"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                Section {
                    AgentRow()
                    NavigationLink(value: YouRoute.voice) {
                        LabeledContent("Voice", value: voiceModeOn ? String(localized: "Voice Mode on") : "")
                    }
                } header: {
                    PhoneSectionHeader(String(localized: "Agent"))
                }
                .phoneRows(.grouped)
                // Apps: what apps opened in Peel may do, then where they come
                // from (Stadeum servers), each with its own states.
                Section {
                    NavigationLink(value: YouRoute.connectedApps) {
                        LabeledContent("Connected apps", value: model.walletConnections.isEmpty ? String(localized: "None") : "\(model.walletConnections.count)")
                    }
                    NavigationLink(value: YouRoute.sitePermissions) {
                        LabeledContent("Site permissions", value: model.sitePermissionOrigins.isEmpty ? String(localized: "None") : "\(model.sitePermissionOrigins.count)")
                    }
                } header: {
                    PhoneSectionHeader(String(localized: "Apps"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                BoxesSection()
                Section {
                    NavigationLink(value: YouRoute.messagingProtocols) {
                        LabeledContent("Messaging Protocols", value: model.enabledProtocolsSummary)
                    }
                } header: {
                    PhoneSectionHeader(String(localized: "Messaging"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                if !model.enabledProtocols.isEmpty {
                    Section {
                        if model.enabledProtocols.contains(.signal) {
                            NavigationLink(value: YouRoute.signal) {
                                LabeledContent {
                                    Text(String(localized: "Enabled"))
                                        .foregroundStyle(SignalBrand.blue)
                                } label: {
                                    HStack(spacing: 8) {
                                        SignalLogo(size: 18)
                                        Text("Signal")
                                    }
                                }
                            }
                        }
                        if model.enabledProtocols.contains(.nostr) {
                            NavigationLink(value: YouRoute.nostr) {
                                LabeledContent {
                                    Text(String(localized: "Enabled"))
                                        .foregroundStyle(NostrBrand.purple)
                                } label: {
                                    HStack(spacing: 8) {
                                        NostrLogo(size: 18)
                                        Text("Nostr")
                                    }
                                }
                            }
                        }
                    } header: {
                        PhoneSectionHeader(String(localized: "Connections"))
                    }
                    .phoneRows(.grouped)
                    .environment(\.surface, .raised)
                }
                Section {
                    NavigationLink(value: YouRoute.boostAmount) {
                        LabeledContent("Boost amount", value: Sats.format(msat: model.boostAmountMsat))
                    }
                    PaymentConfirmationRow()
                } header: {
                    PhoneSectionHeader(String(localized: "Payments"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                Section {
                    AutoDownloadMediaRow()
                    CompressVideosRow()
                } header: {
                    PhoneSectionHeader(String(localized: "Media"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                Section {
                    NavigationLink("Diagnostics", value: YouRoute.diagnostics)
                    LabeledContent("Server") {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(model.myServer ?? String(localized: "None"))
                            Text(model.connection.label)
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                        }
                    }
                    .accessibilityElement(children: .combine)
                } header: {
                    PhoneSectionHeader(String(localized: "Help"))
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
                #if DEBUG
                Section {
                    // Makes a crash record to look at. Launch from the Home
                    // Screen, not Xcode's Run: with a debugger attached the
                    // crash reporter is off and the debugger takes the signal.
                    Button("Force test crash") { Diagnostics.forceTestCrash() }
                } header: {
                    PhoneSectionHeader(String(localized: "Debug"))
                }
                .phoneRows(.grouped)
                #endif
                Section {
                    ForgetAccount(
                        trigger: String(localized: "Forget this account"),
                        explanation: String(localized: "Removes the account and its messages from this iPhone. You need your twelve words to sign back in."),
                        destructiveTrigger: true
                    )
                }
                .phoneRows(.grouped)
            }
            .phoneList(.grouped)
            .phoneFont(.row)
            .task { biometryName = model.biometryName }
            .onCallBannerInset()
            .navigationTitle("You")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $editingName) { NameEditor() }
            .sheet(isPresented: $showingCode) { SheetStack { ContactSheet() } }
            // Leaving You (another tab) ends the one-time note.
            .onDisappear { justChecked = false }
            .navigationDestination(for: YouRoute.self) { route in
                switch route {
                case .voice: VoiceScreen()
                case .words:
                    WordsScreen {
                        // Back on You, which says so once.
                        router.you.removeAll()
                        justChecked = true
                    }
                case .changePIN: ChangePIN()
                case .boostAmount: BoostAmountScreen()
                case .connectedApps: ConnectedAppsScreen()
                case .sitePermissions: SitePermissionsScreen()
                case .messagingProtocols: MessagingProtocolsScreen()
                case .signal: SignalSettingsScreen()
                case .nostr: NostrSettingsScreen()
                case .diagnostics: DiagnosticsScreen()
                case .agent, .server: EmptyView()
                }
            }
        }
    }
}

/// Talking to Peel by voice, off the You page so it stays short: Voice Mode
/// (Peel opening on a mic) and how it talks, then the voice settings for
/// talking from its chat.
private struct VoiceScreen: View {
    @AppStorage(VoiceModeSetting.key) private var voiceModeOn = VoiceModeSetting.defaultValue
    @AppStorage(VoiceModeInteraction.key) private var interaction = VoiceModeInteraction.defaultValue
    @AppStorage(VoiceModeSubtitlesSetting.key) private var showSubtitles = VoiceModeSubtitlesSetting.defaultValue

    var body: some View {
        List {
            Section {
                Toggle(isOn: $voiceModeOn) { Text("Voice Mode") }
                Picker("Interaction mode", selection: $interaction) {
                    ForEach(VoiceModeInteraction.allCases, id: \.self) { mode in
                        Text(mode.accessibilityLabel).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                if interaction.speaksReply {
                    Toggle("Show subtitles", isOn: $showSubtitles)
                }
            } footer: {
                Text("Open Peel on a mic and a text box instead of Chats. The grid icon at the top right turns Voice Mode off.")
            }
            .phoneRows(.grouped)
            Section {
                VoiceModeSettingsFields()
            } header: {
                PhoneSectionHeader(String(localized: "Talking in a chat"))
            } footer: {
                Text("Talk to Peel by voice from its chat. Speech is recognised on this iPhone. Say \"Peel send\" to send. Auto-send after silence can cut you off, so it is off by default.")
            }
            .phoneRows(.grouped)
        }
        .phoneList(.grouped)
        .phoneFont(.row)
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// You at the top of the page, in one card: your photo, your name (tap to
/// change it) on one line, the balance under it (never cut short), and the
/// code button that opens `ContactSheet`.
private struct IdentityCard: View {
    @Environment(AppModel.self) private var model
    let editName: () -> Void
    let showCode: () -> Void

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Avatar(name: model.me.avatarName, url: model.myPhotoURL, size: 56, hue: model.myHue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Button(action: editName) {
                    Text(model.me.name)
                        .phoneFont(PhoneFont(size: 20, weight: .semibold, style: .title3))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(Theme.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Your name, \(model.me.name)")
                .accessibilityHint("Changes your name")
                Text(model.balanceText ?? "–")
                    .phoneFont(PhoneFont(size: 15, style: .subheadline))
                    .monospacedDigit()
                    .foregroundStyle(Theme.quietText(on: .raised))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(model.balanceText.map { String(localized: "Balance, \($0)") } ?? String(localized: "Balance, not known yet"))
            }
            Button(action: showCode) {
                Image(systemName: "qrcode")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: Theme.touchTarget, height: Theme.touchTarget)
                    .background(Theme.background, in: Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.link)
            .accessibilityLabel("Show my contact code")
        }
        .padding(.vertical, Theme.Space.sm)
    }
}

/// The QR code and contact info someone needs to add this account: the full
/// `<pubkey>_<lsp>_<scid>` (`AppModel.myContactInfo`), never the bare public
/// key, which Peel's own Add contact refuses. As the Mac's
/// `ContactInfoSection`, with Copy and Share; from `IdentityCard`.
private struct ContactSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var copiedAt: Date?

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Space.md) {
                Avatar(name: model.me.avatarName, url: model.myPhotoURL, size: 64, hue: model.myHue)
                    .accessibilityHidden(true)
                Text(model.me.name)
                    .phoneFont(.title)
                    .multilineTextAlignment(.center)
                QRCodeTile(text: model.myContactInfo, label: "QR code of your contact info", size: 220)
                    .padding(.top, Theme.Space.sm)
                Text("People scan this, or open the link you send them, to add you.")
                    .phoneFont(.row)
                    .foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                if let info = model.myContactInfo {
                    Button {
                        guard Clipboard.copy(info) else { return }
                        copiedAt = .now
                        CopyFeedback.announce()
                    } label: {
                        CopyLabel("Copy contact info", copiedAt: copiedAt)
                            .frame(maxWidth: .infinity)
                            .environment(\.filledButton, true)
                    }
                    .primaryAction()
                    ShareLink(item: info) { ActionLabel(String(localized: "Share…")) }
                        .secondaryAction()
                } else {
                    Text("Not ready yet")
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, Theme.Space.sm)
        }
        .navigationTitle("Your contact info")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
    }
}

/// Peel, the agent: its avatar, and where it runs. The brain's status
/// reaches the phone with the remote track; until then, it says where to
/// set it up.
private struct AgentRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            PeelLogo(size: 30)
            Text("Peel")
            AgentTag()
            Spacer(minLength: Theme.Space.sm)
            if let connected = model.agent?.connection {
                Text(connected.model)
                    .foregroundStyle(Theme.quietText(on: .raised))
            } else if model.agentChat != nil {
                // Its account is a contact here (set up on the Mac); follows
                // the conversations, so it changes as the contact arrives.
                Text("Ready")
                    .foregroundStyle(Theme.quietText(on: .raised))
            } else {
                Text("Set up on your Mac")
                    .foregroundStyle(Theme.quietText(on: .raised))
            }
        }
        .frame(minHeight: Theme.touchTarget)
        .accessibilityElement(children: .combine)
    }
}

/// Face ID as a check on entering Peel within the PIN timeout
/// (`AppModel.turnOnBiometrics`): on asks for a face, off needs nothing. Not
/// with "When Peel opens", which asks for the PIN every time instead.
private struct BiometricsRow: View {
    @Environment(AppModel.self) private var model
    /// "Face ID", read once by You (a system query).
    let name: String
    @State private var on = false

    var body: some View {
        let everyOpen = model.pinTimeoutHours == 0
        // The notes are part of the label, so they wrap short of the switch.
        Toggle(isOn: Binding(get: { on && !everyOpen }, set: { wanted in
            Task {
                if wanted { _ = await model.turnOnBiometrics() } else { try? await model.turnOffBiometrics() }
                on = await model.biometricsOn()
            }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name)
                Text(everyOpen ? String(localized: "Peel asks for your PIN every time it opens.")
                               : String(localized: "Asks for \(name) when Peel opens, until it asks for your PIN."))
                    .phoneFont(.secondary)
                    .foregroundStyle(Theme.quietText(on: .raised))
                // Turned on on another device: never enrolled from there, only
                // offered; the switch turns it on, through the same PIN step.
                if model.biometricsOffered, !on {
                    Text("\(name) is enabled on your other device")
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.quietText(on: .raised))
                }
            }
            .padding(.trailing, Theme.Space.sm)
        }
        .tint(Theme.accent)
        .disabled(everyOpen)
        .task { on = await model.biometricsOn() }
    }
}

/// When the PIN is asked for (`PINTimeout`): every time Peel opens (at launch
/// and back from the background), after Peel has been away that long (the
/// PIN is kept until then, also if the system ends Peel), or never.
private struct PINTimeoutRow: View {
    @Environment(AppModel.self) private var model
    @State private var problem: String?

    private static let choices = [0, 1, 4, 12, 24, PINTimeout.never]

    var body: some View {
        let current = model.pinTimeoutHours
        Picker("Ask for the PIN", selection: Binding(get: { current }, set: { hours in
            Task {
                do { try await model.setPINTimeout(hours: hours) } catch { problem = PeelError.problem(error) }
            }
        })) {
            ForEach(presets(Self.choices, including: current), id: \.self) { hours in
                Text(Self.label(hours)).tag(hours)
            }
        }
        .pickerStyle(.menu)
        .tint(Theme.quietText(on: .raised))
        if let problem { ProblemText(problem) }
    }

    private static func label(_ hours: Int) -> String {
        switch hours {
        case PINTimeout.never: String(localized: "Never ask for PIN")
        case 0: String(localized: "When Peel opens")
        case 1: String(localized: "After an hour away")
        case 24: String(localized: "After a day away")
        default: String(localized: "After \(hours) hours away")
        }
    }
}

/// The amount over which a payment or boost takes a second tap.
/// Auto download media: off, images, videos, voice messages and files wait for a tap.
private struct AutoDownloadMediaRow: View {
    @Environment(AppModel.self) private var model
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Auto download media", isOn: Binding(get: { model.autoDownloadsMedia }, set: { on in
                Task {
                    do { try await model.setAutoDownloadsMedia(on) } catch { problem = PeelError.problem(error) }
                }
            }))
            .tint(Theme.accent)
            Text("Off: images, videos, voice messages and files wait for a tap.")
                .phoneFont(.secondary)
                .foregroundStyle(Theme.secondaryText)
        }
        if let problem { ProblemText(problem) }
    }
}

/// Compress videos for upload: a video over the send limit is compressed
/// before it is sent (`VideoCompressor`); off, it is refused for its size.
private struct CompressVideosRow: View {
    @AppStorage(Engine.compressVideosKey) private var compress = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Compress large videos", isOn: $compress)
                .tint(Theme.accent)
            Text("Automatically compress videos larger than 100 MB before uploading.")
                .phoneFont(.secondary)
                .foregroundStyle(Theme.secondaryText)
        }
    }
}

private struct PaymentConfirmationRow: View {
    @Environment(AppModel.self) private var model
    @State private var problem: String?

    private static let choices: [UInt64] = [0, 100, 1_000, 10_000].map { $0 * Sats.msatPerSat }

    var body: some View {
        let current = model.paymentConfirmationMsat
        Picker("Confirm payments", selection: Binding(get: { current }, set: { msat in
            Task {
                do { try await model.setPaymentConfirmation(msat: msat) } catch { problem = PeelError.problem(error) }
            }
        })) {
            ForEach(presets(Self.choices, including: current), id: \.self) { msat in
                Text(msat == 0 ? String(localized: "Always") : String(localized: "Over \(Sats.format(msat: msat))")).tag(msat)
            }
        }
        .pickerStyle(.menu)
        .tint(Theme.quietText(on: .raised))
        if let problem { ProblemText(problem) }
    }
}

/// What the one-tap Boost tips: presets, or another amount. A preset tapped
/// is its own confirmation (it names the amount); a typed amount over the
/// confirmation threshold takes the touch-safe second tap, as a payment does.
private struct BoostAmountScreen: View {
    @Environment(AppModel.self) private var model
    @State private var custom = ""
    @State private var attempt = PaymentAttempt()
    @FocusState private var customFocused: Bool

    private static let choices: [UInt64] = [10, 50, 100, 500, 1_000].map { $0 * Sats.msatPerSat }

    var body: some View {
        let current = model.boostAmountMsat
        List {
            Section {
                ForEach(Self.choices, id: \.self) { msat in
                    Button {
                        attempt.armed = nil
                        Task { _ = await attempt.run { _ in await model.setBoostAmount(msat: msat, confirmedMsat: msat) } }
                    } label: {
                        HStack {
                            Text(Sats.format(msat: msat)).monospacedDigit().foregroundStyle(Theme.text)
                            Spacer()
                            if msat == current {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                            }
                        }
                        .frame(minHeight: Theme.touchTarget)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(msat == current ? .isSelected : [])
                }
            } footer: {
                Text("Boost tips a message this much in one tap.")
            }
            .phoneRows(.grouped)
            Section {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    SatsInput(label: String(localized: "Another amount"), text: $custom, focused: $customFocused)
                    TouchPayButton(verb: String(localized: "Save"), totalMsat: Sats.msat(custom), attempt: attempt, send: { confirmed in
                        guard let typed = Sats.msat(custom) else { return .refused(String(localized: "Enter an amount.")) }
                        return await model.setBoostAmount(msat: typed, confirmedMsat: confirmed)
                    }, sent: {
                        custom = ""
                        customFocused = false
                    })
                }
                .padding(.vertical, Theme.Space.sm)
            } header: {
                PhoneSectionHeader(String(localized: "Another amount"))
            }
            .phoneRows(.grouped)
        }
        .phoneList(.grouped)
        .navigationTitle("Boost amount")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The name others see on the messages sent from now on.
private struct NameEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var working = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    var body: some View {
        StepPage(title: String(localized: "Your name"), problem: problem) {
            TextField("Name", text: $draft)
                .font(Theme.font(17))
                .textContentType(.nickname)
                .submitLabel(.done)
                .focused($focused)
                .onSubmit { Task { await save() } }
                .padding(.horizontal, Theme.Space.md)
                .frame(height: 50)
                .fieldBox(focused: focused)
        } actions: {
            Button { Task { await save() } } label: { ActionLabel(String(localized: "Save"), working: working) }
                .primaryAction()
                .disabled(draft.trimmed.isEmpty || draft.trimmed == model.myAlias || working)
        }
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            draft = model.myAlias ?? ""
            focused = true
        }
    }

    private func save() async {
        guard !draft.trimmed.isEmpty, !working else { return }
        working = true
        defer { working = false }
        do {
            try await model.setName(draft.trimmed)
            dismiss()
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "save your name"))
        }
    }
}

/// Old PIN, new PIN, the new one again, on the keypad; then the words are
/// sealed again (and Face ID, if on, keeps the new PIN).
private struct ChangePIN: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private enum Step { case old, new, confirm }
    @State private var step = Step.old
    @State private var old = ""
    @State private var new = ""
    @State private var confirmation = ""
    @State private var working = false
    @State private var note: String?

    var body: some View {
        Group {
            switch step {
            case .old:
                PinPrompt(title: String(localized: "Enter your current PIN"), detail: note, pin: $old) { step = .new }
            case .new:
                PinPrompt(title: String(localized: "Choose a new PIN"), detail: note, pin: $new) {
                    note = nil
                    step = .confirm
                }
            case .confirm:
                PinPrompt(title: String(localized: "Enter the new PIN again"), detail: note, pin: $confirmation, working: working) {
                    Task { await submit() }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reset(to step: Step, note: String?) {
        if step == .old { old = "" }
        new = ""
        confirmation = ""
        self.note = note
        self.step = step
    }

    private func submit() async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            try await model.changePIN(from: old, to: new, confirmation: confirmation)
            dismiss()
        } catch let error as SecretStoreFailure where error == .wrongPIN {
            reset(to: .old, note: PIN.problem(error))
        } catch {
            reset(to: .new, note: String(localized: "\(PeelError.problem(error, couldNot: String(localized: "change the PIN"))) Choose the new PIN again."))
        }
    }
}

/// Under `IdentityCard` until the twelve words are checked against paper
/// (`AppModel.wordsConfirmed`): what is at stake, the whole row opening Back
/// up account. There is no Dismiss; passing the check is what removes it,
/// and the tab's badge.
private struct BackupCard: View {
    var body: some View {
        NavigationLink(value: YouRoute.words) {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Theme.attention)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Back up your account")
                        .phoneFont(PhoneFont(size: 17, weight: .semibold, style: .body))
                    Text("If you lose this iPhone, you lose the account and its sats.")
                        .phoneFont(PhoneFont(size: 15, style: .subheadline))
                        .foregroundStyle(Theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 6)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Once, at the top of You right after the three-word check passes; gone
/// after a few seconds or when You is left. Says what the person did, not
/// that Peel holds anything: the words are theirs to keep.
private struct WordsCheckedNote: View {
    var body: some View {
        Label {
            Text("Words checked. Keep your paper somewhere safe.")
        } icon: {
            Image(systemName: "checkmark").foregroundStyle(Theme.confirmed)
        }
        .accessibilityAddTraits(.isStaticText)
    }
}

/// Back up account. Not checked: what the twelve words are and how to keep
/// them, then Back up now: the PIN, the words (masked until Reveal, hidden
/// again after 90 s or when Peel leaves the screen, covered in the app
/// switcher's snapshot), and three of them typed back from paper, which
/// records them as checked and calls `onChecked` (back to You). Checked:
/// Recovery words, a reminder and Show words.
private struct WordsScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let onChecked: () -> Void

    private static let shownFor: TimeInterval = 90

    /// Back up now: the words shown lead to the check.
    @State private var backingUp = false
    /// The three words typed back, after "I've written them down".
    @State private var checking = false
    @State private var asking = false
    @State private var pin = ""
    @State private var words: [String] = []
    @State private var check = WordCheck()
    @State private var visible = false
    @State private var hideAt = Date.distantPast
    @State private var working = false
    @State private var problem: String?
    /// Bumped by `hide`, so a PIN check still running when the words are
    /// hidden does not show them after all.
    @State private var generation = 0

    var body: some View {
        Group {
            if asking {
                PinPrompt(title: String(localized: "Enter your PIN"), detail: problem ?? String(localized: "To show your twelve words."), pin: $pin, working: working) {
                    Task { await reveal() }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { hide() } }
                }
            } else if !words.isEmpty, checking {
                StepPage(title: String(localized: "Check what you wrote"), detail: String(localized: "Type these three words from your paper."), problem: problem) {
                    WordCheckBoxes(check: $check) { Task { await confirm() } }
                } actions: {
                    Button { Task { await confirm() } } label: { ActionLabel(String(localized: "Check"), working: working) }
                        .primaryAction()
                        .disabled(!check.isFilled || working)
                    Button { showWordsAgain() } label: { ActionLabel(String(localized: "Show words again")) }
                        .secondaryAction()
                        .disabled(working)
                }
            } else if !words.isEmpty {
                StepPage(title: String(localized: "Your twelve words"), detail: String(localized: "Anyone with these words controls your account. Keep them on paper.")) {
                    NumberedWords(places: Array(words.indices)) { index in
                        Text(visible ? words[index] : "••••••")
                            .font(Theme.font(16))
                            .foregroundStyle(visible ? Theme.text : Theme.secondaryText)
                        Spacer(minLength: 0)
                    }
                    .privacySensitive()
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Hides in \(max(0, Int(hideAt.timeIntervalSince(context.date).rounded(.up)))) s")
                            .font(Theme.font(14))
                            .monospacedDigit()
                            .foregroundStyle(Theme.secondaryText)
                    }
                } actions: {
                    if backingUp {
                        Button { startCheck() } label: { ActionLabel(String(localized: "I've written them down")) }.primaryAction()
                        Button { visible.toggle() } label: { ActionLabel(visible ? String(localized: "Mask") : String(localized: "Reveal")) }.secondaryAction()
                    } else {
                        Button { visible.toggle() } label: { ActionLabel(visible ? String(localized: "Mask") : String(localized: "Reveal")) }.primaryAction()
                        Button { hide() } label: { ActionLabel(String(localized: "Hide")) }.secondaryAction()
                    }
                }
                .task(id: hideAt) {
                    try? await Task.sleep(for: .seconds(Self.shownFor))
                    if !Task.isCancelled { hide() }
                }
            } else if model.wordsConfirmed {
                StepPage(title: String(localized: "Recovery words"),
                         detail: String(localized: "Your twelve words are your account. Your paper copy is the only way back to it on a new phone."),
                         problem: problem) {
                    BackupSteps(steps: BackupSteps.reminders)
                } actions: {
                    Button { Task { await start(backingUp: false) } } label: { ActionLabel(String(localized: "Show words")) }
                        .secondaryAction()
                    if model.profile?.requiresPIN == true { PinFirstNote() }
                }
            } else {
                StepPage(title: String(localized: "Back up account"),
                         detail: String(localized: "Your twelve words are your account. Write them down so you can get it back if you lose this iPhone."),
                         problem: problem) {
                    BackupSteps(steps: BackupSteps.tutorial)
                } actions: {
                    Button { Task { await start(backingUp: true) } } label: { ActionLabel(String(localized: "Back up now")) }
                        .primaryAction()
                    if model.profile?.requiresPIN == true { PinFirstNote() }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { hide() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { hide() }
        }
    }

    private func start(backingUp: Bool) async {
        self.backingUp = backingUp
        checking = false
        check = WordCheck()
        problem = nil
        guard model.profile?.requiresPIN == true else { return await reveal() }
        // Always the typed PIN, whatever the timeout or Face ID.
        pin = ""
        asking = true
    }

    private func reveal() async {
        guard !working else { return }
        working = true
        defer { working = false }
        let started = generation
        do {
            let revealed = try await model.revealWords(pin: pin)
            guard generation == started else { return }
            show(revealed)
        } catch {
            guard generation == started else { return }
            problem = PIN.problem(error)
        }
        pin = ""
    }

    private func show(_ revealed: [String]) {
        words = revealed
        asking = false
        visible = false
        problem = nil
        hideAt = .now.addingTimeInterval(Self.shownFor)
    }

    /// From the shown words to typing three back; the words stay in memory
    /// to check against, out of sight.
    private func startCheck() {
        check = WordCheck()
        problem = nil
        visible = false
        checking = true
    }

    private func showWordsAgain() {
        checking = false
        problem = nil
        hideAt = .now.addingTimeInterval(Self.shownFor)
    }

    private func confirm() async {
        guard !working, check.isFilled else { return }
        working = true
        defer { working = false }
        let started = generation
        do {
            try await model.confirmWords(check.byPosition, of: words)
            hide()
            onChecked()
        } catch {
            guard generation == started else { return }
            problem = PeelError.problem(error)
        }
    }

    private func hide() {
        generation += 1
        problem = nil
        words = []
        backingUp = false
        checking = false
        check = WordCheck()
        pin = ""
        asking = false
        visible = false
    }
}

/// What the twelve words are and how to keep them: the tutorial before Back
/// up now, or, once checked, the reminders on Recovery words.
private struct BackupSteps: View {
    let steps: [String]

    static let tutorial = [
        String(localized: "Anyone with your words controls your account and its sats. Never share them."),
        String(localized: "No one can reset them, not even Peel. Lose this iPhone and the words, and the account is gone."),
        String(localized: "Write them on paper, in order. Not in a screenshot, a note or the cloud."),
        String(localized: "Then type three of them back to check your copy."),
    ]
    static let reminders = [
        String(localized: "Anyone with your words controls your account and its sats. Never share them."),
        String(localized: "No one can reset them, not even Peel."),
        String(localized: "Keep the paper somewhere safe and offline. Not in a screenshot, a note or the cloud."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            ForEach(steps.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.sm) {
                    Text(verbatim: "\(index + 1)")
                        .font(Theme.font(16, .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.secondaryText)
                        .frame(minWidth: 16, alignment: .leading)
                    Text(steps[index])
                        .font(Theme.font(16))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Under the button that asks for it, so the PIN prompt is no surprise.
private struct PinFirstNote: View {
    var body: some View {
        Text("Asks for your PIN first.")
            .phoneFont(.secondary)
            .foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity)
    }
}
