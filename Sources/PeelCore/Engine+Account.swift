import Foundation
import Sphinxrs

extension Engine {
    // MARK: - Pure helpers

    public static func generateMnemonic() throws -> String {
        let entropy = (0..<16).map { _ in UInt8.random(in: .min ... .max) }
        return try Sphinxrs.mnemonicFromEntropy(entropy: entropy.hex)
    }

    /// Checks twelve words and returns them in canonical form.
    public static func validate(mnemonic: String) throws -> String {
        let words = normalise(mnemonic: mnemonic)
        _ = try Sphinxrs.mnemonicToSeed(mnemonic: words)
        return words
    }

    /// The words in whatever someone typed or pasted: any case, separated by
    /// whitespace or commas.
    public static func words(in text: String) -> [String] {
        text.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
    }

    static func normalise(mnemonic: String) -> String {
        words(in: mnemonic).joined(separator: " ")
    }

    /// The seed the words make, as the engine holds it: one derivation for
    /// opening an account and for checking words against it.
    static func seed(of mnemonic: String) throws -> String {
        try Sphinxrs.mnemonicToSeed(mnemonic: normalise(mnemonic: mnemonic))
    }

    /// Why an invite cannot sign up an account, found before anything is
    /// made: what onboarding checks on the invite step, and what sends it
    /// back to the start when signing up fails over the invite.
    public struct InviteProblem: Error, CustomStringConvertible, Sendable {
        public let description: String
    }

    /// The invite in `text` when it can sign up an account: any form an
    /// invite comes in (`peel://join`, `sphinx.chat://`, strut's join link,
    /// as its `peel://join` link) that the core reads, naming a server Peel
    /// connects to. No network: it says the invite is well formed, not that
    /// the server still holds it. Throws `InviteProblem`.
    public static func signupInvite(_ text: String) throws -> Invite {
        guard let invite = try? parseInvite(InviteLink.normalized(text)) else {
            throw InviteProblem(description: String(localized: "That doesn't look like a Peel invite.", table: "Shared"))
        }
        guard let server = invite.server?.nilIfEmpty, (try? ServerAddress.named(server)) != nil else {
            throw InviteProblem(description: String(localized: "the invite does not say which server to use", table: "Shared"))
        }
        return invite
    }

    public static func parseInvite(_ text: String) throws -> Invite {
        let parsed = try Sphinxrs.parseInvite(inviteQr: text.trimmingCharacters(in: .whitespacesAndNewlines))
        return Invite(
            code: parsed.code,
            server: parsed.lspHost,
            inviterContactInfo: parsed.inviterContactInfo,
            inviterAlias: parsed.inviterAlias
        )
    }

    /// The contacts an account holds, without deriving its seed.
    public static func contacts(in storage: Storage) throws -> [Contact] {
        try contacts(in: storage.loadCoreState())
    }

    static func index(_ contacts: [Contact]) -> [UInt64: String] {
        Dictionary(contacts.map { ($0.childIndex, $0.pubkey) }, uniquingKeysWith: { $1 })
    }

    static func contacts(in state: [String: Data]) throws -> [Contact] {
        let json = try Sphinxrs.listContacts(state: StateCodec.encode(state))
        return try JSONDecoder().decode([Contact].self, from: Data(json.utf8))
    }

    static func isRegistered(_ state: [String: Data]) -> Bool {
        state["my_scid"] != nil && state["server_pubkey"] != nil
    }

    // MARK: - The words written down

    /// How many of the twelve words a check asks back.
    private static let wordsChecked = 3

    /// Positions (0 to 11, in order) of the words a check asks back,
    /// chosen at random.
    public static func wordsToCheck() -> [Int] {
        (0..<12).shuffled().prefix(wordsChecked).sorted()
    }

    /// Whether this account's words were checked, here or by restoring
    /// from them. Accounts from before the check have no record: not checked.
    public func wordsConfirmed() throws -> Bool {
        try storage.value(for: .wordsConfirmed) == "1"
    }

    /// Records that the words were written down, if each of `answers`
    /// (typed back, by position 0 to 11; at least `wordsChecked`) matches
    /// the word there. `mnemonic` is the words as shown (just made, or read
    /// with the PIN); another account's are refused. A mismatch throws
    /// `wrongWords` with the positions, never the words, and records nothing.
    public func confirmWords(_ answers: [Int: String], mnemonic: String) throws {
        let words = Self.words(in: mnemonic)
        guard words.count == 12, (try? Self.seed(of: mnemonic)) == seed else { throw Failure.notThisAccountsWords }
        guard answers.count >= Self.wordsChecked, answers.keys.allSatisfy(words.indices.contains) else {
            throw PeelError(String(localized: "three of the twelve words are needed", table: "Shared"))
        }
        let wrong = answers.filter { Self.words(in: $0.value) != [words[$0.key]] }.keys.sorted()
        guard wrong.isEmpty else { throw Failure.wrongWords(positions: wrong.map { $0 + 1 }) }
        try storage.set("1", for: .wordsConfirmed)
    }

    // MARK: - Account

    public var isRegistered: Bool { Self.isRegistered(state) }

    /// The invite this account signed up with (`Setting.invite`).
    func storedInvite() throws -> Invite? {
        JSON.decode(Invite.self, from: try storage.value(for: .invite))
    }

    func storeInvite(_ invite: Invite) throws {
        try storage.set(String(decoding: try JSONEncoder().encode(invite), as: UTF8.self), for: .invite)
    }

    /// Adds whoever sent the invite this account signed up with as its
    /// first contact, as the official apps do, once the account is online
    /// (`cameOnline`): in the background, paying `keyExchangeMsat` from the
    /// invite's sats with no checks, with the invite's code so their app
    /// sees it used. The invite is forgotten as the key exchange starts, so
    /// it goes at most once; one that never left (`notConnected`) keeps it
    /// for the next connection, and any other failure is reported.
    @discardableResult
    func addInviterIfPending() -> Task<Void, Never>? {
        guard let invite = try? storedInvite() else { return nil }
        do { try storage.set("", for: .invite) } catch { return nil }
        guard let inviter = invite.inviterContactInfo else { return nil }
        return Self.background { [weak self] in await self?.addInviter(inviter, of: invite) }
    }

    private func addInviter(_ inviter: String, of invite: Invite) async {
        do {
            try await addContact(inviter, alias: invite.inviterAlias, inviteCode: invite.code)
        } catch Failure.notConnected {
            try? storeInvite(invite)
        } catch {
            emit.yield(.coreError("adding your inviter as a contact: \(PeelError.readable(error))"))
        }
    }

    /// The name and photo this account sends with its messages.
    public var myAlias: String { alias }
    public var myPhotoURL: String? { photoURL.httpsOnly }
    /// The aliases each tribe echoed back on this account's own messages,
    /// by tribe; with the name, what a mention of it looks like there
    /// (`ownMentionAliases`). Changes arrive as `.echoedAliases`.
    public var echoedOwnAliases: [String: Set<String>] { echoedAliases }

    /// The name others see. Names are not core state and the server keeps no
    /// profile: it travels with each message sent from now on (and with a
    /// tribe join), and a contact's app takes the newest one it sees, as with
    /// the official apps. Nothing is announced and sent messages keep the old one.
    public func setAlias(_ alias: String) throws {
        let alias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else { throw Failure.emptyName }
        try storage.set(alias, for: .alias)
        self.alias = alias
        emit.yield(.profile(alias: alias, photoURL: myPhotoURL))
        checkMentionsIfNeeded()
    }

    /// Re-checks stored tribe messages for mentions of this account whenever
    /// the aliases that name it have changed since the last check (or were
    /// never checked: history stored before mentions were flagged), only in
    /// the tribes affected unless the account's alias changed. Runs in the
    /// background, off this actor, once at a time; a change meanwhile starts
    /// another when it ends. Not during a restore, which flags what it stores
    /// and checks at its end. Called on rename, when an echo brings a new
    /// alias, and at the end of each history sync.
    func checkMentionsIfNeeded() {
        guard mentionScan == nil, !restoring, !alias.isEmpty else { return }
        let own = tribes.values.filter { !$0.left && $0.myAlias != nil }.map { ($0.pubkey, $0.sentAlias(account: alias)) }
        let mark = MentionScan(sent: tribeAlias(alias), echoed: echoedAliases, own: Dictionary(own) { $1 })
        let last = (try? storage.value(for: .mentionScan)).flatMap(MentionScan.init(stored:))
        guard mark != last, let stored = mark.stored else { return }
        let chats = mark.chats(changedSince: last)
        let storage = storage
        mentionScan = Task.detached { [weak self] in
            let result = Result {
                try storage.rescanMentions(sent: mark.sent, echoed: mark.echoed, own: mark.own ?? [:], in: chats)
                try storage.set(stored, for: .mentionScan)
            }
            await self?.mentionScanEnded(result)
        }
    }

    /// The aliases may have changed while the scan ran; a failed one waits
    /// for the next trigger.
    private func mentionScanEnded(_ result: Result<Void, any Error>) {
        mentionScan = nil
        switch result {
        case .success: checkMentionsIfNeeded()
        case .failure(let error): emit.yield(.coreError("checking mentions: \(PeelError.readable(error))"))
        }
    }

    /// The photo others see beside this account's messages: an https URL, or
    /// empty for none. It travels like the name. `uploadPhoto` puts a picture
    /// from this Mac on the memes server and passes its link here.
    public func setPhotoURL(_ url: String) throws {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.isEmpty || url.httpsOnly != nil else { throw Failure.photoNotHTTPS }
        try storage.set(url, for: .photoURL)
        photoURL = url
        emit.yield(.profile(alias: alias, photoURL: myPhotoURL))
    }

    /// Makes a picture this account's photo, as the Mac app's profile screen
    /// does (`uploadPicture`). Returns the link.
    @discardableResult
    public func uploadPhoto(_ file: URL) async throws -> String {
        let url = try await uploadPicture(file)
        try setPhotoURL(url)
        return url
    }

    /// Puts a picture on the memes server as the Mac app's
    /// `uploadPublicImage` does, for a profile photo or a tribe's image: a
    /// JPEG at quality 0.5 (here also at most 1024 px on its long side)
    /// uploaded in the clear to the `/public` route. Returns its public link.
    public func uploadPicture(_ file: URL) async throws -> String {
        let memes = try memesServer()
        let limit = Self.attachmentLimit
        let jpeg = try await Task.detached { try ProfilePhoto.jpeg(from: file, limit: limit) }.value
        let muid = try await withMemes(memes) { token in
            try await memes.upload(
                jpeg, as: OutgoingFile(fileName: "image.jpg", mediaType: "image/jpg"), token: token, route: "public"
            )
        }
        return memes.publicURL(muid).absoluteString
    }

    /// When an app asks for the PIN (`PINTimeout`): 0 every time it opens,
    /// hours without use, `PINTimeout.never` never; nil that this account has
    /// never set it. Kept in the official `pin_timeout`'s form and
    /// converted here (`PINTimeout.peelHours(fromOfficial:)`).
    public func pinTimeoutHours() throws -> Int? {
        try storage.preference(.pinTimeout).map(PINTimeout.peelHours(fromOfficial:))
    }

    public func setPINTimeout(hours: Int) throws {
        try set(.pinTimeout, PINTimeout.officialHours(fromPeel: hours))
    }

    /// Whether an app's notifications may show what a message says; on
    /// unless turned off.
    public func notificationShowsText() throws -> Bool {
        try storage.preference(.notificationText) ?? true
    }

    public func setNotificationShowsText(_ shows: Bool) throws {
        try set(.notificationText, shows)
    }

    /// Whether received media (images, videos, voice messages, payment
    /// pictures) downloads on its own; on unless turned off (also for a
    /// preferences file from before the setting). Off: only a tap fetches.
    /// To make it off by default, flip the `?? true` here and in `AppModel`
    /// (the property's initial value, its reset and its two reads of settings).
    public func autoDownloadsMedia() throws -> Bool {
        try storage.preference(.autoDownloadMedia) ?? true
    }

    public func setAutoDownloadsMedia(_ on: Bool) throws {
        try set(.autoDownloadMedia, on)
    }

    /// Whether the chat list is on Recent, as synced between the account's
    /// devices (`peel.chats_recent_view`); nil until it was ever chosen, when
    /// the local layout's `combinedView` stands.
    public func chatsRecentView() throws -> Bool? {
        try storage.preference(.chatsRecentView)
    }

    public func setChatsRecentView(_ recent: Bool) throws {
        try set(.chatsRecentView, recent)
    }

    /// Account-wide enabled optional messaging protocols (`peel.enabled_protocols`),
    /// defaulting to empty (`[]`) for pure-Sphinx accounts.
    public func enabledProtocols() throws -> EnabledProtocols {
        try storage.preference(.enabledProtocols) ?? .empty
    }

    /// Replaces the account-wide enabled optional messaging protocols and schedules sync.
    public func setEnabledProtocols(_ value: EnabledProtocols) throws {
        try set(.enabledProtocols, value)
    }

    /// Enables an optional messaging protocol across the account and schedules sync.
    @discardableResult
    public func enableProtocol(_ id: MessagingProtocolID, at now: Date = .now) throws -> EnabledProtocols {
        let next = try enabledProtocols().enabling(id, at: now)
        try set(.enabledProtocols, next)
        return next
    }

    /// Disables an optional messaging protocol across the account and schedules sync.
    @discardableResult
    public func disableProtocol(_ id: MessagingProtocolID, at now: Date = .now) throws -> EnabledProtocols {
        let next = try enabledProtocols().disabling(id, at: now)
        try set(.enabledProtocols, next)
        return next
    }

    /// Upgrade compatibility (plan.md Contracts §1): if `peel.enabled_protocols` has never been
    /// written yet on this account and the device already has an active linked Signal account
    /// or connected Nostr identity, seeds `peel.enabled_protocols` with those protocols once so
    /// existing users are not silently disconnected. If the preference is already set (even to `[]`),
    /// returns it unchanged.
    @discardableResult
    public func migrateExistingProtocolsIfNeeded(
        hasLinkedSignal: Bool,
        hasConnectedNostr: Bool,
        at now: Date = .now
    ) throws -> EnabledProtocols {
        if let existing = try storage.preference(.enabledProtocols) {
            return existing
        }
        var detected: [MessagingProtocolID] = []
        if hasLinkedSignal { detected.append(.signal) }
        if hasConnectedNostr { detected.append(.nostr) }
        guard !detected.isEmpty else { return .empty }
        let value = EnabledProtocols(
            protocols: detected,
            updatedAt: Int64((now.timeIntervalSince1970 * 1000).rounded())
        )
        try set(.enabledProtocols, value)
        return value
    }

    /// What an app's notification does; banner and sound unless chosen.
    public func notificationStyle() throws -> NotificationPolicy.Style {
        try storage.preference(.notificationStyle) ?? .default
    }

    public func setNotificationStyle(_ style: NotificationPolicy.Style) throws {
        try set(.notificationStyle, style)
    }

    /// The name of the sound a notification plays; "" is the default.
    public func notificationSound() throws -> String {
        try storage.preference(.notificationSound) ?? ""
    }

    public func setNotificationSound(_ name: String) throws {
        try set(.notificationSound, name)
    }

    /// Which sidebar sections are open and shown in full; the defaults
    /// until one is saved, and for a field the saved one lacks.
    public func sidebarLayout() throws -> ChatSections.Layout {
        JSON.decode(ChatSections.Layout.self, from: try storage.value(for: .sidebarLayout)) ?? ChatSections.Layout()
    }

    public func setSidebarLayout(_ layout: ChatSections.Layout) throws {
        try storage.set(String(decoding: try JSONEncoder().encode(layout), as: UTF8.self), for: .sidebarLayout)
    }

    /// The wallet connections an earlier build granted to the Hive
    /// workspaces `ids` (peer ids), forgotten: on the iPhone a workspace's
    /// pages (`WalletScope.org`), on the Mac its apps through Peel's own
    /// strut (`WalletScope.app` with that peer). A connection is found by
    /// its key alone, and a linked Stadeum server goes on Peel's strut
    /// under its short name: left there, a grant to `@acme/board` would be
    /// taken up by any server named acme that has a `board`, within its
    /// budget with no sheet. The apps must ask again; their payments stay
    /// in history. Never a box's own (`org:box:…`), nor the person's own apps'.
    public func forgetWalletConnections(ofWorkspaces ids: [String]) throws {
        let ids = Set(ids.filter(AgentArtifact.Handle.isPeerID))
        guard !ids.isEmpty else { return }
        for connection in try storage.walletConnections() {
            let granted = ids.contains { id in
                connection.key == WalletScope.org(peer: id).key || connection.key.hasPrefix(WalletScope.app(peer: id, name: "").key)
            }
            if granted { try storage.deleteWalletConnection(key: connection.key) }
        }
    }

    /// What an earlier build kept of the apps pinned from Hive's workspaces
    /// (each one's name, title, icon and version, `Storage.Setting.pinnedAppRecords`),
    /// cleared: nothing reads it, and disconnecting Hive, which wiped it, is
    /// gone. Nothing is written when there is nothing kept.
    public func forgetPinnedAppRecords() throws {
        guard try storage.value(for: .pinnedAppRecords)?.isEmpty == false else { return }
        try storage.set("", for: .pinnedAppRecords)
    }

    /// The system automations Peel has turned on once, by workflow
    /// (`Setting.systemAutomationsOn`).
    public func systemAutomationsOn() throws -> Set<String> {
        JSON.decode(Set<String>.self, from: try storage.value(for: .systemAutomationsOn)) ?? []
    }

    public func setSystemAutomationsOn(_ workflows: Set<String>) throws {
        try storage.set(String(decoding: try JSONEncoder().encode(workflows.sorted()), as: UTF8.self), for: .systemAutomationsOn)
    }

    /// The Jamie picked for calls in each chat (`Setting.callJamie`).
    public func callJamie() throws -> [String: String] {
        JSON.decode([String: String].self, from: try storage.value(for: .callJamie)) ?? [:]
    }

    public func setCallJamie(_ picks: [String: String]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try storage.set(String(decoding: try encoder.encode(picks), as: UTF8.self), for: .callJamie)
    }

    /// What an app shows of the account when it opens, read in one call off
    /// its actor. A setting that cannot be read is nil, as each getter's
    /// failure would be.
    public struct Settings: Sendable {
        public let alias: String
        public let photoURL: String?
        public let echoedAliases: [String: Set<String>]
        public let contactInfo: String?
        /// The server this account talks to, as `host:port`.
        public let server: String?
        public let callServer: String?
        public let pinTimeoutHours: Int?
        public let balanceMsat: UInt64?
        public let paymentConfirmationMsat: UInt64?
        public let boostAmountMsat: UInt64?
        public let notificationShowsText: Bool?
        public let autoDownloadsMedia: Bool?
        public let notificationStyle: NotificationPolicy.Style?
        public let notificationSound: String?
        public let sidebarLayout: ChatSections.Layout?
        public let chatsRecentView: Bool?
        public let callJamie: [String: String]?
        public let wordsConfirmed: Bool?
        public let connection: ConnectionState
        /// A restore from the words has not finished (`Setting.needsRestore`).
        public let restoring: Bool
    }

    public func settings() -> Settings {
        Settings(
            alias: myAlias, photoURL: myPhotoURL, echoedAliases: echoedOwnAliases,
            contactInfo: try? storage.value(for: .contactInfo), server: try? storage.value(for: .server),
            callServer: try? callServer(), pinTimeoutHours: try? pinTimeoutHours(),
            balanceMsat: try? storage.balanceMsat(),
            paymentConfirmationMsat: try? paymentConfirmationMsat(), boostAmountMsat: try? boostAmountMsat(),
            notificationShowsText: try? notificationShowsText(),
            autoDownloadsMedia: try? autoDownloadsMedia(),
            notificationStyle: try? notificationStyle(), notificationSound: try? notificationSound(), sidebarLayout: try? sidebarLayout(),
            chatsRecentView: (try? chatsRecentView()) ?? nil,
            callJamie: try? callJamie(), wordsConfirmed: try? wordsConfirmed(), connection: connection, restoring: restoring
        )
    }

    /// A server's `host[:port]`: the setting if recorded, else `fallback`,
    /// except on a local test server, which has none unless named.
    func configuredHost(_ setting: Setting, default fallback: String) throws -> String? {
        if let host = try storage.value(for: setting) { return host }
        guard let server, !ServerAddress.isLoopback(host: server.host) else { return nil }
        return fallback
    }

    public func setServer(_ server: ServerAddress) throws {
        try storage.set(server.description, for: .server)
        self.server = server
    }

    /// The tribes server this account's own tribes are listed on, as `host[:port]`.
    public func setTribeHost(_ host: String) throws {
        guard TribeLink.isPlainHost(host) else { throw Failure.unreadableTribeHost(host) }
        try storage.set(host, for: .tribeHost)
    }

    /// The memes server attachments go to and come from, as `host[:port]`.
    public func setMemesHost(_ host: String) throws {
        _ = try MemesServer(host: host)
        try storage.set(host, for: .memesHost)
    }

    /// The call server calls are started on, as `host[:port]`.
    public func setCallServer(_ host: String) throws {
        let host = host.lowercased()
        guard TribeLink.baseURL(host) != nil else { throw Failure.unreadableCallServer(host) }
        try storage.set(host, for: .callServer)
        // Its socket would otherwise stay open to the old server.
        if let old = calls, old.host != host {
            calls = nil
            Task { await old.close() }
        }
    }

    public func contacts() throws -> [Contact] {
        try Self.contacts(in: state)
    }
}
