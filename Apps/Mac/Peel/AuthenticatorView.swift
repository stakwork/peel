import PeelCore
import PeelUI
import SwiftUI

/// Peel Authenticator on Mac (left rail › Authenticator).
///
/// Requires Touch ID or Mac system password every time it opens, immediately
/// re-locks when navigating away, sleeping, or after 60s idle (not when
/// switching to another app), copies codes concealed (`org.nspasteboard.ConcealedType`, local-only)
/// with 30-second auto-clear, and syncs encrypted via `/preferences`.
struct AuthenticatorView: View {
    @Environment(AppModel.self) private var model

    @State private var searchQuery = ""
    @State private var unlocking = false
    @State private var authFailed = false
    @State private var showingAdd = false
    @State private var pendingConfirm: PendingConfirm?
    @State private var entryToDelete: AuthenticatorEntry?
    @State private var copiedID: String?
    @State private var copiedAt: Date?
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
        VStack(spacing: 0) {
            DetailHeader(title: String(localized: "Authenticator")) {
                EmptyView()
            } trailing: {
                if model.authenticatorUnlocked {
                    HStack(spacing: Theme.Space.sm) {
                        Button("Add account") {
                            model.noteAuthenticatorActivity()
                            showingAdd = true
                        }
                        .buttonStyle(.peel(.outline, size: .sm))
                        IconButton("lock", help: String(localized: "Lock Authenticator"), size: .md) {
                            dismissTransientState()
                            model.lockAuthenticator()
                        }
                    }
                }
            }
            if model.authenticatorUnlocked {
                unlockedBody
            } else {
                lockedBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .task {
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
                // A lock (idle, sleep) mid-confirmation must not lose an account that may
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
        .onDisappear {
            dismissTransientState()
            model.lockAuthenticator()
            // Leaving drops a link never confirmed, so it can't pull Peel back here at every unlock.
            model.pendingAuthenticatorURI = nil
        }
        .sheet(isPresented: $showingAdd) {
            MacAddAuthenticatorSheet(
                cancel: { showingAdd = false },
                onParsed: { uri in
                    showingAdd = false
                    model.noteAuthenticatorActivity()
                    Task { await add(uri) }
                }
            )
        }
        .sheet(item: $pendingConfirm) { item in
            MacConfirmAuthenticatorSheet(uri: item.uri) {
                pendingConfirm = nil
                model.noteAuthenticatorActivity()
            }
            .environment(model)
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

    private var lockedBody: some View {
        VStack(spacing: Theme.Space.md) {
            Image(systemName: "lock.shield")
                .font(.system(size: 40))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text("Authenticator is locked")
                .font(Theme.font(16, .semibold))
            Text("Verify with Touch ID or your Mac password to view your 2FA codes.")
                .font(Theme.font(13))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            if authFailed {
                ProblemText(String(localized: "Verification didn't complete. Try again to view your codes."))
            }
            Button {
                Task { await attemptUnlock() }
            } label: {
                Text("Unlock Authenticator")
                    .buttonProgress(unlocking)
            }
            .buttonStyle(.peel(.primary))
            .disabled(unlocking)
            .padding(.top, Theme.Space.xs)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var unlockedBody: some View {
        if model.authenticatorEntries.isEmpty {
            VStack(spacing: 0) {
                if let skew = significantClockSkewSeconds {
                    clockSkewBanner(seconds: skew)
                        .padding(.horizontal, Theme.Space.xl)
                        .padding(.top, Theme.Space.lg)
                }
                EmptyState(String(localized: "No authenticator accounts yet")) {
                    Button("Add account") {
                        model.noteAuthenticatorActivity()
                        showingAdd = true
                    }
                    .buttonStyle(.peel(.primary))
                    .padding(.top, Theme.Space.xs)
                }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    if let skew = significantClockSkewSeconds {
                        clockSkewBanner(seconds: skew)
                    }
                    if let problem {
                        Callout(.attention, detail: problem, dismiss: { self.problem = nil })
                    }
                    FormTextField(
                        label: String(localized: "Search accounts"),
                        prompt: String(localized: "Search accounts"),
                        text: $searchQuery,
                        systemImage: "magnifyingglass"
                    )
                    .onChange(of: searchQuery) { _, _ in
                        model.noteAuthenticatorActivity()
                    }

                    if filteredEntries.isEmpty {
                        EmptyState(String(localized: "No matching accounts."), size: .sm)
                            .padding(.vertical, Theme.Space.xl)
                    } else {
                        // Tick once per second only for live code rows so search keeps focus cleanly.
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            VStack(spacing: Theme.Space.sm) {
                                ForEach(filteredEntries) { entry in
                                    MacAuthenticatorRow(
                                        entry: entry,
                                        date: context.date,
                                        copiedAt: copiedID == entry.id ? copiedAt : nil,
                                        onCopy: { code in copyCode(code, entryID: entry.id) },
                                        onDelete: {
                                            model.noteAuthenticatorActivity()
                                            entryToDelete = entry
                                        }
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(Theme.Space.xl)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    private func clockSkewBanner(seconds: Int) -> some View {
        Callout(
            .attention,
            String(localized: "Mac clock looks out of sync"),
            detail: String(localized: "Your clock differs from server time by about \(seconds) seconds. Verification codes may not work until automatic date and time is enabled in System Settings.")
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
        copiedAt = .now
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
        copiedID = nil
        copiedAt = nil
        showingAdd = false
        pendingConfirm = nil
        entryToDelete = nil
        searchQuery = ""
        problem = nil
    }
}

private struct MacAuthenticatorRow: View {
    let entry: AuthenticatorEntry
    let date: Date
    let copiedAt: Date?
    let onCopy: (String) -> Void
    let onDelete: () -> Void

    private var code: String {
        (try? TOTPGenerator.code(for: entry, at: date)) ?? String(repeating: "•", count: entry.digits)
    }

    private var expiringSoon: Bool {
        TOTPGenerator.remainingSeconds(at: date, period: entry.period) <= 5
    }

    var body: some View {
        Card(.raised) {
            HStack(spacing: Theme.Space.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayTitle)
                        .font(Theme.font(14, .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                    if let subtitle = entry.displaySubtitle {
                        Text(subtitle)
                            .font(Theme.font(12))
                            .foregroundStyle(Theme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: Theme.Space.md)
                Text(TOTPGenerator.formatCode(code))
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(expiringSoon ? Theme.attention : Theme.accent)
                CountdownRing(date: date, period: entry.period, size: 30)
                Button {
                    if let valid = try? TOTPGenerator.code(for: entry, at: date) {
                        onCopy(valid)
                    }
                } label: {
                    CopyLabel(String(localized: "Copy"), systemImage: "doc.on.doc", iconOnly: false, copiedAt: copiedAt)
                }
                .buttonStyle(.peel(.outline, size: .sm))
                IconButton("trash", help: String(localized: "Delete account"), size: .md, action: onDelete)
            }
            .padding(.horizontal, Theme.Space.lg)
            .padding(.vertical, Theme.Space.md)
        }
    }
}

/// Mac sheet for adding a 2FA account by pasting an `otpauth://` URI or
/// entering a manual Base32 setup key. Saved straight away unless it clashes.
private struct MacAddAuthenticatorSheet: View {
    let cancel: () -> Void
    let onParsed: (TOTPUri) -> Void

    @State private var linkText = ""
    @State private var issuer = ""
    @State private var account = ""
    @State private var secret = ""
    @State private var algorithm: TOTPAlgorithm = .sha1
    @State private var digits = 6
    @State private var periodText = "30"
    @State private var manualMode = false
    @State private var showAdvanced = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            HStack {
                Text("Add authenticator account")
                    .font(Theme.font(16, .bold))
                Spacer()
                IconButton("xmark", help: String(localized: "Close"), action: cancel)
            }

            HStack(spacing: Theme.Space.sm) {
                Button("Paste otpauth:// link") {
                    manualMode = false
                    problem = nil
                }
                .buttonStyle(.peel(manualMode ? .outline : .primary, size: .sm))
                Button("Enter setup key") {
                    manualMode = true
                    problem = nil
                }
                .buttonStyle(.peel(manualMode ? .primary : .outline, size: .sm))
            }

            if !manualMode {
                FormItem(label: String(localized: "Authenticator link")) {
                    HStack(spacing: Theme.Space.sm) {
                        FormTextField(
                            label: String(localized: "Authenticator link"),
                            prompt: "otpauth://totp/...",
                            text: $linkText,
                            monospaced: true,
                            focusOnAppear: true
                        )
                        Button("Paste") {
                            if let pasted = Clipboard.paste()?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
                                linkText = pasted
                                problem = nil
                            }
                        }
                        .buttonStyle(.peel(.outline, size: .md))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    FormItem(label: String(localized: "Service")) {
                        FormTextField(
                            label: String(localized: "Service"),
                            prompt: String(localized: "e.g. GitHub"),
                            text: $issuer,
                            focusOnAppear: true
                        )
                    }
                    FormItem(label: String(localized: "Account")) {
                        FormTextField(
                            label: String(localized: "Account"),
                            prompt: String(localized: "e.g. alice@example.com"),
                            text: $account
                        )
                    }
                    FormItem(label: String(localized: "Setup key")) {
                        FormTextField(
                            label: String(localized: "Setup key"),
                            prompt: "JBSWY3DPEHPK3PXP",
                            text: $secret,
                            monospaced: true
                        )
                    }
                    DisclosureButton(open: $showAdvanced) {
                        Text("Advanced options")
                    }
                    if showAdvanced {
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            FormItem(label: String(localized: "Algorithm")) {
                                HStack(spacing: Theme.Space.xs) {
                                    ForEach(TOTPAlgorithm.allCases, id: \.self) { alg in
                                        Button(alg.rawValue) { algorithm = alg }
                                            .buttonStyle(.peel(algorithm == alg ? .primary : .outline, size: .sm))
                                    }
                                }
                            }
                            HStack(spacing: Theme.Space.md) {
                                FormItem(label: String(localized: "Digits")) {
                                    HStack(spacing: Theme.Space.xs) {
                                        ForEach([6, 8], id: \.self) { count in
                                            Button("\(count) digits") { digits = count }
                                                .buttonStyle(.peel(digits == count ? .primary : .outline, size: .sm))
                                        }
                                    }
                                }
                                FormItem(label: String(localized: "Interval (seconds)")) {
                                    FormTextField(label: String(localized: "Interval (seconds)"), prompt: "30", text: $periodText)
                                        .frame(width: 90)
                                }
                            }
                        }
                    }
                }
            }

            FormFooter(problem: problem) {
                Button("Cancel", action: cancel)
                    .buttonStyle(.peel(.outline))
                Button("Continue", action: submit)
                    .buttonStyle(.peel(.primary))
                    .disabled(continueDisabled)
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 460)
        .background(Theme.sidebar)
        .foregroundStyle(Theme.text)
        .endsEditingOnClick()
    }

    private var continueDisabled: Bool {
        if !manualMode {
            return linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        if !manualMode {
            do {
                let parsed = try TOTPUri.parse(linkText)
                problem = nil
                onParsed(parsed)
            } catch let error as TOTPUriError {
                problem = error.description
            } catch {
                problem = TOTPUriError.invalidURI.description
            }
            return
        }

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

/// Confirmation on Mac before saving an account from a link opened from outside
/// Peel, or one that clashes with a saved account (Keep both / Replace).
private struct MacConfirmAuthenticatorSheet: View {
    let uri: TOTPUri
    let done: () -> Void

    @Environment(AppModel.self) private var model
    @State private var conflict: AuthenticatorConflict = .none
    @State private var saving = false
    @State private var problem: String?
    @State private var copiedAt: Date?
    @State private var replacing: AuthenticatorEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            HStack {
                Text("Confirm authenticator account")
                    .font(Theme.font(16, .bold))
                Spacer()
                IconButton("xmark", help: String(localized: "Close"), action: done)
            }

            Card(.inset) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let preview = (try? TOTPGenerator.code(for: uri, at: context.date)) ?? String(repeating: "•", count: uri.digits)
                    HStack(spacing: Theme.Space.md) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(uri.displayTitle)
                                .font(Theme.font(15, .semibold))
                            if let subtitle = uri.displaySubtitle {
                                Text(subtitle)
                                    .font(Theme.font(12))
                                    .foregroundStyle(Theme.secondaryText)
                            }
                            Text(TOTPGenerator.formatCode(preview))
                                .font(.system(size: 26, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Theme.accent)
                                .padding(.top, 4)
                        }
                        Spacer()
                        CountdownRing(date: context.date, period: uri.period, size: 36)
                        // Copy, to finish turning on 2FA on the service's page before saving.
                        Button(action: copyCode) {
                            CopyLabel(String(localized: "Copy"), copiedAt: copiedAt)
                        }
                        .buttonStyle(.peel(.outline, size: .sm))
                    }
                    .padding(Theme.Space.lg)
                }
            }

            if uri.algorithm != .sha1 || uri.digits != 6 || uri.period != 30 {
                Text("\(uri.algorithm.rawValue) · \(uri.digits) digits · \(uri.period) s")
                    .font(Theme.font(12))
                    .foregroundStyle(Theme.secondaryText)
            }

            if uri.isWeakSecret {
                Callout(
                    .attention,
                    String(localized: "Short setup key"),
                    detail: String(localized: "This key is shorter than 128 bits, which is common on older services. It will still work in Peel.")
                )
            }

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

            FormFooter(problem: problem) {
                switch conflict {
                case .none:
                    Button("Cancel", action: done)
                        .buttonStyle(.peel(.outline))
                    Button {
                        Task { await save(resolution: .rejectOnConflict) }
                    } label: {
                        Text("Add account").buttonProgress(saving)
                    }
                    .buttonStyle(.peel(.primary))
                    .disabled(saving)
                case .exactDuplicate:
                    Button("Close", action: done)
                        .buttonStyle(.peel(.primary))
                case .sameLabelDifferentSecret(let existing):
                    Button("Cancel", action: done)
                        .buttonStyle(.peel(.outline))
                    Button {
                        replacing = existing
                    } label: {
                        Text("Replace existing").buttonProgress(saving)
                    }
                    .buttonStyle(.peel(.outline))
                    .disabled(saving)
                    Button {
                        Task { await save(resolution: .keepBoth) }
                    } label: {
                        Text("Keep both").buttonProgress(saving)
                    }
                    .buttonStyle(.peel(.primary))
                    .disabled(saving)
                }
            }
        }
        .padding(Theme.Space.xl)
        .frame(width: 440)
        .background(Theme.sidebar)
        .foregroundStyle(Theme.text)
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

    private func copyCode() {
        guard let code = try? TOTPGenerator.code(for: uri, at: .now) else { return }
        Clipboard.copySecret(code, clearAfter: .seconds(30))
        CopyFeedback.announce()
        model.noteAuthenticatorActivity()
        copiedAt = .now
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
