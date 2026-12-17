import PeelCore
import PeelUI
import SwiftUI

/// Peel Authenticator on iPhone (You › Security › Authenticator).
///
/// Always requires a fresh Face ID / Touch ID / device passcode check on entry,
/// immediately re-locks on leaving, app background/switcher (`scenePhase != .active`),
/// or 60 seconds of inactivity, hides secrets from screenshots/app switcher via
/// `.privacySensitive()`, and copies codes concealed with 30-second auto-clear.
struct AuthenticatorScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase

    @State private var searchQuery = ""
    @State private var unlocking = false
    @State private var authFailed = false
    @State private var showingScanner = false
    @State private var showingManualEntry = false
    @State private var pendingConfirm: PendingConfirm?
    @State private var entryToDelete: AuthenticatorEntry?
    @State private var copiedID: String?
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var problem: String?

    private struct PendingConfirm: Identifiable {
        let id = UUID()
        let uri: TOTPUri
    }

    private var filteredEntries: [AuthenticatorEntry] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.authenticatorEntries }
        return model.authenticatorEntries.filter { entry in
            entry.issuer.localizedCaseInsensitiveContains(query)
                || entry.account.localizedCaseInsensitiveContains(query)
        }
    }

    private var significantClockSkewSeconds: Int? {
        guard let skew = model.authenticatorClockSkew,
              abs(skew) > TOTPGenerator.clockSkewThreshold else { return nil }
        return Int(abs(skew).rounded())
    }

    var body: some View {
        Group {
            if model.authenticatorUnlocked {
                unlockedContent
                    .privacySensitive()
            } else {
                lockedContent
            }
        }
        .navigationTitle("Authenticator")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.authenticatorUnlocked {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            model.noteAuthenticatorActivity()
                            showingScanner = true
                        } label: {
                            Label("Scan QR code", systemImage: "qrcode.viewfinder")
                        }
                        Button {
                            model.noteAuthenticatorActivity()
                            showingManualEntry = true
                        } label: {
                            Label("Enter setup key", systemImage: "keyboard")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add authenticator account")
                }
            }
        }
        .task {
            // Fresh biometric / device passcode gate every time Authenticator opens.
            if !model.authenticatorUnlocked {
                await attemptUnlock()
            } else {
                consumePendingURI()
            }
        }
        .onChange(of: model.authenticatorUnlocked) { _, unlocked in
            if unlocked {
                consumePendingURI()
            } else {
                // A lock (background, idle) mid-confirmation must not lose an account that may
                // already be enabled on the service: it comes back after the next unlock.
                if let pending = pendingConfirm { model.pendingAuthenticatorURI = pending.uri }
                dismissTransientState()
            }
        }
        .onChange(of: model.pendingAuthenticatorURI) { _, _ in
            if model.authenticatorUnlocked {
                consumePendingURI()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Locking clears the screen's state through the onChange above.
            if phase != .active, model.authenticatorUnlocked {
                model.lockAuthenticator()
            }
        }
        .onDisappear {
            dismissTransientState()
            model.lockAuthenticator()
            // Leaving drops a link never confirmed, so it can't pull Peel back here at every unlock.
            model.pendingAuthenticatorURI = nil
        }
        .sheet(isPresented: $showingScanner) {
            CodeScanner(
                title: String(localized: "Scan QR code"),
                prompt: String(localized: "Point the camera at a 2FA QR code."),
                pasteInstead: String(localized: "enter the setup key"),
                cancel: { showingScanner = false }
            ) { code in
                do {
                    let parsed = try TOTPUri.parse(code)
                    showingScanner = false
                    model.noteAuthenticatorActivity()
                    Task { await add(parsed) }
                    return nil
                } catch let error as TOTPUriError {
                    return error.description
                } catch {
                    return TOTPUriError.invalidURI.description
                }
            }
        }
        .sheet(isPresented: $showingManualEntry) {
            SheetStack {
                ManualAuthenticatorEntrySheet { uri in
                    showingManualEntry = false
                    model.noteAuthenticatorActivity()
                    Task { await add(uri) }
                }
            }
        }
        .sheet(item: $pendingConfirm) { item in
            SheetStack {
                ConfirmAuthenticatorSheet(uri: item.uri) {
                    pendingConfirm = nil
                    model.noteAuthenticatorActivity()
                }
                .privacySensitive()
            }
        }
        .alert(
            String(localized: "Delete \(entryToDelete?.displayTitle ?? "")?"),
            isPresented: Binding(
                get: { entryToDelete != nil },
                set: { if !$0 { entryToDelete = nil } }
            ),
            presenting: entryToDelete
        ) { entry in
            Button("Delete", role: .destructive) {
                Task { await delete(entry) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("Removing this code from Peel won't turn off two-factor authentication on \(entry.displayTitle). Make sure you still have another authenticator or backup codes saved first.")
        }
    }

    private var lockedContent: some View {
        VStack(spacing: Theme.Space.lg) {
            Spacer()
            Image(systemName: "lock.shield")
                .font(.system(size: 48))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(spacing: Theme.Space.xs) {
                Text("Authenticator is locked")
                    .phoneFont(.headline)
                Text(
                    BiometricUnlock.deviceOwnerAuthAvailable
                        ? String(localized: "Verify with Face ID, Touch ID, or your device passcode to view your 2FA codes.")
                        : String(localized: "Set a device passcode in Settings to unlock Peel Authenticator.")
                )
                .phoneFont(.secondary)
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.xl)
            }
            if authFailed {
                ProblemText(String(localized: "Verification didn't complete. Try again to view your codes."))
            }
            if BiometricUnlock.deviceOwnerAuthAvailable {
                Button {
                    Task { await attemptUnlock() }
                } label: {
                    ActionLabel(String(localized: "Unlock"), working: unlocking)
                }
                .primaryAction()
                .disabled(unlocking)
                .padding(.horizontal, Theme.phoneGutter)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
    }

    @ViewBuilder private var unlockedContent: some View {
        if model.authenticatorEntries.isEmpty {
            VStack(spacing: Theme.Space.lg) {
                if let skew = significantClockSkewSeconds {
                    clockSkewBanner(seconds: skew)
                        .padding(.horizontal, Theme.phoneGutter)
                        .padding(.top, Theme.Space.md)
                }
                Spacer()
                Image(systemName: "lock.shield")
                    .font(.system(size: 44))
                    .foregroundStyle(Theme.secondaryText)
                    .accessibilityHidden(true)
                VStack(spacing: Theme.Space.xs) {
                    Text("No authenticator accounts yet")
                        .phoneFont(.headline)
                }
                VStack(spacing: Theme.Space.sm) {
                    Button {
                        model.noteAuthenticatorActivity()
                        showingScanner = true
                    } label: {
                        ActionLabel(String(localized: "Scan QR code"))
                    }
                    .primaryAction()
                    Button {
                        model.noteAuthenticatorActivity()
                        showingManualEntry = true
                    } label: {
                        ActionLabel(String(localized: "Enter setup key"))
                    }
                    .secondaryAction()
                }
                .padding(.horizontal, Theme.phoneGutter)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.background.ignoresSafeArea())
        } else {
            List {
                if let skew = significantClockSkewSeconds {
                    Section {
                        clockSkewBanner(seconds: skew)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                if let problem {
                    Section {
                        Callout(.attention, detail: problem, dismiss: { self.problem = nil })
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                Section {
                    ForEach(filteredEntries) { entry in
                        AuthenticatorEntryRow(
                            entry: entry,
                            copied: copiedID == entry.id,
                            onCopy: { code in copyCode(code, entryID: entry.id) }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                model.noteAuthenticatorActivity()
                                entryToDelete = entry
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                        .contextMenu {
                            Button {
                                if let code = try? TOTPGenerator.code(for: entry, at: .now) {
                                    copyCode(code, entryID: entry.id)
                                }
                            } label: {
                                Label("Copy code", systemImage: "doc.on.doc")
                            }
                            Button(role: .destructive) {
                                model.noteAuthenticatorActivity()
                                entryToDelete = entry
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .phoneRows(.grouped)
                .environment(\.surface, .raised)
            }
            .phoneList(.grouped)
            .searchable(text: $searchQuery, prompt: Text("Search accounts"))
            .onChange(of: searchQuery) { _, _ in
                model.noteAuthenticatorActivity()
            }
        }
    }

    private func clockSkewBanner(seconds: Int) -> some View {
        Callout(
            .attention,
            String(localized: "Device clock looks out of sync"),
            detail: String(localized: "Your clock differs from server time by about \(seconds) seconds. Codes may not work until Set Automatically is turned on in Settings → General → Date & Time.")
        )
    }

    private func attemptUnlock() async {
        guard !unlocking else { return }
        unlocking = true
        authFailed = false
        let passed = await model.unlockAuthenticator()
        unlocking = false
        if passed {
            consumePendingURI()
        } else {
            authFailed = true
        }
    }

    /// Saves an account added here straight away; a clash (or a failure) goes to the
    /// confirmation sheet, which offers the choice or shows the problem.
    private func add(_ uri: TOTPUri) async {
        do {
            if try await model.addAuthenticatorEntryUnlessConflict(uri) == .none { return }
        } catch {}
        pendingConfirm = PendingConfirm(uri: uri)
    }

    private func consumePendingURI() {
        guard model.authenticatorUnlocked, let uri = model.takePendingAuthenticatorURI() else { return }
        pendingConfirm = PendingConfirm(uri: uri)
    }

    private func copyCode(_ code: String, entryID: String) {
        Clipboard.copySecret(code, clearAfter: .seconds(30))
        CopyFeedback.announce()
        model.noteAuthenticatorActivity()
        copiedID = entryID
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: CopyFeedback.hold)
            if !Task.isCancelled, copiedID == entryID { copiedID = nil }
        }
    }

    private func delete(_ entry: AuthenticatorEntry) async {
        do {
            try await model.deleteAuthenticatorEntry(id: entry.id)
            problem = nil
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "delete the authenticator account"))
        }
    }

    private func dismissTransientState() {
        copiedResetTask?.cancel()
        copiedResetTask = nil
        copiedID = nil
        showingScanner = false
        showingManualEntry = false
        pendingConfirm = nil
        entryToDelete = nil
        searchQuery = ""
        problem = nil
    }
}

private struct AuthenticatorEntryRow: View {
    let entry: AuthenticatorEntry
    let copied: Bool
    let onCopy: (String) -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let code = (try? TOTPGenerator.code(for: entry, at: context.date)) ?? String(repeating: "•", count: entry.digits)
            let expiringSoon = TOTPGenerator.remainingSeconds(at: context.date, period: entry.period) <= 5
            Button {
                if let valid = try? TOTPGenerator.code(for: entry, at: .now) {
                    onCopy(valid)
                }
            } label: {
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.displayTitle)
                            .phoneFont(.row.weight(.semibold))
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                        if let subtitle = entry.displaySubtitle {
                            Text(subtitle)
                                .phoneFont(.secondary)
                                .foregroundStyle(Theme.quietText(on: .raised))
                                .lineLimit(1)
                        }
                        HStack(spacing: Theme.Space.sm) {
                            Text(TOTPGenerator.formatCode(code))
                                .font(.system(size: 28, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(expiringSoon ? Theme.attention : Theme.accent)
                            if copied {
                                Label("Copied", systemImage: "checkmark")
                                    .phoneFont(.secondary)
                                    .foregroundStyle(Theme.confirmed)
                            }
                        }
                        .padding(.top, 2)
                    }
                    Spacer(minLength: Theme.Space.sm)
                    CountdownRing(date: context.date, period: entry.period, size: 36)
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Tap to copy verification code")
        }
    }
}

/// Manual Base32 setup key entry (or paste an `otpauth://` URI directly).
private struct ManualAuthenticatorEntrySheet: View {
    let onParsed: (TOTPUri) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var issuer = ""
    @State private var account = ""
    @State private var secret = ""
    @State private var algorithm: TOTPAlgorithm = .sha1
    @State private var digits = 6
    @State private var periodText = "30"
    @State private var showAdvanced = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                TextField("Service (e.g. GitHub)", text: $issuer)
                    .textInputAutocapitalization(.words)
                TextField("Account (e.g. alice@example.com)", text: $account)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
            } header: {
                PhoneSectionHeader(String(localized: "Account"))
            }
            .phoneRows(.grouped)

            Section {
                HStack(spacing: Theme.Space.sm) {
                    TextField("Setup key or otpauth:// link", text: $secret)
                        .font(Theme.code(14))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    PasteButton(payloadType: String.self) { items in
                        if let first = items.first {
                            handlePaste(first)
                        }
                    }
                    .peelPasteButton()
                    .labelStyle(.iconOnly)
                    .accessibilityLabel("Paste")
                }
            } header: {
                PhoneSectionHeader(String(localized: "Setup key"))
            } footer: {
                Text("Enter the Base32 key shown by the service, or paste a full otpauth:// setup link.")
            }
            .phoneRows(.grouped)

            Section {
                DisclosureGroup("Advanced options", isExpanded: $showAdvanced) {
                    Picker("Algorithm", selection: $algorithm) {
                        ForEach(TOTPAlgorithm.allCases, id: \.self) { alg in
                            Text(alg.rawValue).tag(alg)
                        }
                    }
                    Picker("Digits", selection: $digits) {
                        Text("6 digits").tag(6)
                        Text("8 digits").tag(8)
                    }
                    HStack {
                        Text("Interval (seconds)")
                        Spacer()
                        TextField("30", text: $periodText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 72)
                    }
                }
            }
            .phoneRows(.grouped)

            if let problem {
                Section {
                    ProblemText(problem)
                }
                .phoneRows(.grouped)
            }
        }
        .phoneList(.grouped)
        .navigationTitle("Enter setup key")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Continue") { submit() }
                    .disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func handlePaste(_ pasted: String) {
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("otpauth://") {
            do {
                let parsed = try TOTPUri.parse(trimmed)
                problem = nil
                onParsed(parsed)
                return
            } catch let error as TOTPUriError {
                problem = error.description
                return
            } catch {
                problem = TOTPUriError.invalidURI.description
                return
            }
        }
        secret = trimmed
        problem = nil
    }

    private func submit() {
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSecret.lowercased().hasPrefix("otpauth://") || trimmedSecret.lowercased().hasPrefix("otpauth-migration://") {
            do {
                let parsed = try TOTPUri.parse(trimmedSecret)
                problem = nil
                onParsed(parsed)
            } catch let error as TOTPUriError {
                problem = error.description
            } catch {
                problem = TOTPUriError.invalidURI.description
            }
            return
        }

        guard let period = Int(periodText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            problem = TOTPUriError.invalidPeriod.description
            return
        }
        do {
            let parsed = try TOTPUri(
                issuer: issuer,
                account: account,
                secret: trimmedSecret,
                algorithm: algorithm,
                digits: digits,
                period: period
            )
            problem = nil
            onParsed(parsed)
        } catch let error as TOTPUriError {
            problem = error.description
        } catch {
            problem = PeelError.problem(error)
        }
    }
}

/// Confirmation before saving an account from a link opened from outside Peel,
/// or one that clashes with a saved account. Never overwrites silently.
private struct ConfirmAuthenticatorSheet: View {
    let uri: TOTPUri
    let done: () -> Void

    @Environment(AppModel.self) private var model
    @State private var conflict: AuthenticatorConflict = .none
    @State private var saving = false
    @State private var problem: String?
    @State private var copiedAt: Date?
    @State private var replacing: AuthenticatorEntry?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Card(.inset, radius: Theme.Radius.panel) {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let previewCode = (try? TOTPGenerator.code(for: uri, at: context.date)) ?? String(repeating: "•", count: uri.digits)
                        HStack(spacing: Theme.Space.md) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(uri.displayTitle)
                                    .phoneFont(.headline)
                                    .foregroundStyle(Theme.text)
                                if let subtitle = uri.displaySubtitle {
                                    Text(subtitle)
                                        .phoneFont(.secondary)
                                        .foregroundStyle(Theme.secondaryText)
                                }
                                Text(TOTPGenerator.formatCode(previewCode))
                                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Theme.accent)
                                    .padding(.top, 4)
                            }
                            Spacer(minLength: Theme.Space.sm)
                            CountdownRing(date: context.date, period: uri.period, size: 40)
                        }
                        .padding(Theme.Space.lg)
                    }
                }

                if uri.algorithm != .sha1 || uri.digits != 6 || uri.period != 30 {
                    Text("\(uri.algorithm.rawValue) · \(uri.digits) digits · \(uri.period) s")
                        .phoneFont(.secondary)
                        .foregroundStyle(Theme.secondaryText)
                }

                if uri.isWeakSecret {
                    Callout(
                        .attention,
                        String(localized: "Short setup key"),
                        detail: String(localized: "This key is shorter than 128 bits, which is common on older services. It will still work in Peel.")
                    )
                }

                // Copy, to finish turning on 2FA on the service's page before saving.
                Button {
                    guard let code = try? TOTPGenerator.code(for: uri, at: .now) else { return }
                    Clipboard.copySecret(code, clearAfter: .seconds(30))
                    CopyFeedback.announce()
                    model.noteAuthenticatorActivity()
                    copiedAt = .now
                } label: {
                    CopyLabel(String(localized: "Copy code"), copiedAt: copiedAt)
                        .frame(maxWidth: .infinity)
                }
                .secondaryAction()

                switch conflict {
                case .none:
                    EmptyView()
                case .exactDuplicate:
                    Callout(
                        .attention,
                        String(localized: "Already saved"),
                        detail: String(localized: "This exact authenticator account and key are already saved in Peel.")
                    )
                case .sameLabelDifferentSecret:
                    Callout(
                        .attention,
                        String(localized: "Account already exists"),
                        detail: String(localized: "An authenticator account with this name already exists with a different key. Choose whether to keep both or replace the existing one.")
                    )
                }

                if let problem {
                    ProblemText(problem)
                }
            }
            .padding(Theme.phoneGutter)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                switch conflict {
                case .none:
                    Button {
                        Task { await save(resolution: .rejectOnConflict) }
                    } label: {
                        ActionLabel(String(localized: "Add account"), working: saving)
                    }
                    .primaryAction()
                    .disabled(saving)
                case .exactDuplicate:
                    Button {
                        done()
                    } label: {
                        ActionLabel(String(localized: "Close"))
                    }
                    .secondaryAction()
                case .sameLabelDifferentSecret(let existing):
                    Button {
                        Task { await save(resolution: .keepBoth) }
                    } label: {
                        ActionLabel(String(localized: "Keep both"), working: saving)
                    }
                    .primaryAction()
                    .disabled(saving)
                    Button {
                        replacing = existing
                    } label: {
                        ActionLabel(String(localized: "Replace existing"), working: saving)
                    }
                    .secondaryAction()
                    .disabled(saving)
                }
            }
            .padding(.horizontal, Theme.phoneGutter)
            .padding(.top, Theme.Space.sm)
            .padding(.bottom, Theme.Space.md)
            .background(Theme.background)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("Add authenticator")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: done)
            }
        }
        .task {
            conflict = (try? await model.checkAuthenticatorConflict(for: uri)) ?? .none
        }
        .alert(
            String(localized: "Replace \(replacing?.displayTitle ?? "")?"),
            isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } }),
            presenting: replacing
        ) { existing in
            Button("Replace", role: .destructive) {
                Task { await save(resolution: .replace(id: existing.id)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The old key is removed from Peel on all your devices. Its codes stop showing in Peel, and two-factor authentication stays on at the service.")
        }
    }

    private func save(resolution: AuthenticatorConflictResolution) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            _ = try await model.addAuthenticatorEntry(uri, resolution: resolution)
            done()
        } catch {
            problem = PeelError.problem(error, couldNot: String(localized: "save the authenticator account"))
        }
    }
}
