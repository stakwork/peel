import Foundation
import Security

/// A local account: where its database lives and where its twelve words are kept.
public struct Profile: Sendable {
    public enum Kind: Sendable {
        /// An account the app owns: words in the Keychain, behind a PIN.
        case app
        /// A throwaway account for the command-line harness: words in a plain
        /// file, so tools can run unattended. Never for a real account.
        case development
    }

    public let name: String
    public let kind: Kind
    public let directory: URL
    public let secrets: any SecretStore
    /// The agent's connected model and its API key: in the Keychain for an
    /// app profile, in an owner-only file beside the words for a
    /// development one. Never in a database (docs/phases/09-agents.md).
    public let agentCredential: any SecretItem
    /// The key Peel's strut encrypts its secrets with (`STRUT_SECRET_KEY`),
    /// made when it first starts (`BundledStrut`).
    public let strutKey: any SecretItem
    /// Where Peel Home is (`Brain`): none kept is this Mac; the mark that it
    /// moved to a home server (docs/always-on.md).
    public let brain: any SecretItem
    /// Face ID as a check on entering, opt-in (`BiometricUnlock`); nil for a
    /// development profile, which has no PIN.
    public let biometrics: BiometricUnlock?
    /// The PIN kept between unlocks while the PIN timeout has not run out
    /// (`RememberedPIN`); nil for a development profile.
    public let rememberedPIN: RememberedPIN?

    /// Names are path components, so only plain characters are allowed.
    public init(name: String, kind: Kind) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard (1...64).contains(name.count), name.unicodeScalars.allSatisfy(allowed.contains),
              !["." , "..", "dev"].contains(name.lowercased()) else {
            throw PeelError("\"\(name)\" is not a valid profile name; use letters, digits, dot, dash or underscore")
        }
        self.name = name
        self.kind = kind
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Peel")
        switch kind {
        case .app:
            directory = root.appendingPathComponent(name)
            secrets = KeychainSecretStore(account: name)
            // Readable while the Mac is locked once it has been unlocked since
            // it started: a scheduled run uses the agent's key then. The rest
            // stays readable only unlocked: strut starts with the account,
            // behind the PIN, and keeps its key in memory after.
            agentCredential = KeychainItem(service: "dev.peel.agent", account: name,
                                           accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
            strutKey = KeychainItem(service: "dev.peel.strut", account: name)
            brain = KeychainItem(service: "dev.peel.brain", account: name)
            biometrics = BiometricUnlock(flag: KeychainItem(service: "dev.peel.biometric-check", account: name),
                                         checker: SystemBiometricChecker(),
                                         legacy: KeychainBiometricKeeper(account: name))
            rememberedPIN = RememberedPIN(item: KeychainItem(service: "dev.peel.pin", account: name))
        case .development:
            directory = root.appendingPathComponent("dev/\(name)")
            (secrets, agentCredential, strutKey, brain) = Self.files(in: directory)
            biometrics = nil
            rememberedPIN = nil
        }
    }

    /// A development profile in a directory of the caller's choosing: the
    /// integration tests' temporary accounts (`@testable` only). Given the
    /// parts of an app profile's lock, it locks as one does.
    init(developmentAt directory: URL, words: (any SecretStore)? = nil, biometrics: BiometricUnlock? = nil,
         rememberedPIN: RememberedPIN? = nil) {
        name = directory.lastPathComponent
        kind = .development
        self.directory = directory
        let files = Self.files(in: directory)
        secrets = words ?? files.0
        (agentCredential, strutKey, brain) = (files.1, files.2, files.3)
        self.biometrics = biometrics
        self.rememberedPIN = rememberedPIN
    }

    /// A development profile's words, agent key, strut's key and where Peel Home
    /// is, in files beside its database.
    private static func files(in directory: URL) -> (any SecretStore, any SecretItem, any SecretItem, any SecretItem) {
        (FileSecretStore(file: directory.appendingPathComponent("mnemonic")),
         FileItem(file: directory.appendingPathComponent("agent-credential")),
         FileItem(file: directory.appendingPathComponent("strut-key")),
         FileItem(file: directory.appendingPathComponent("brain")))
    }

    /// Where an earlier build kept its Hive pairing (a device credential and
    /// its workspaces' tokens): in the Keychain under a fixed account, and
    /// before that under the profile's name, or a development profile's
    /// `hive` file. Nothing reads them; they are only removed.
    private var legacyHive: [any SecretItem] {
        switch kind {
        case .app:
            ["device", name].map {
                KeychainItem(service: "dev.peel.hive", account: $0, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
            }
        case .development:
            [FileItem(file: directory.appendingPathComponent("hive"))]
        }
    }

    /// The ids of the Hive workspaces an earlier build's pairing kept (its
    /// `peers`), read only to let go of what was granted to them before
    /// the pairing is removed (`Engine.forgetWalletConnections(ofWorkspaces:)`).
    /// None when nothing is kept, or what is kept cannot be read. Never
    /// their tokens.
    public func legacyHiveWorkspaces() -> [String] {
        legacyHive.flatMap { item -> [String] in
            guard let data = try? item.read(), let kept = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let peers = kept["peers"] as? [[String: Any]] else { return [] }
            return peers.compactMap { $0["id"] as? String }
        }
    }

    /// Removes the Hive pairing an earlier build kept, touching nothing
    /// else (`boxes` stays). Each place is tried; the first that could not
    /// be removed is thrown after the rest.
    public func deleteLegacyHive() throws {
        var failure: (any Error)?
        for item in legacyHive {
            do { try item.delete() } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// The home server as a peer of the Mac's strut while Peel Home is there
    /// (`HomePeer`, docs/always-on.md): its address, CA and a person token
    /// that lives about a year. In the Keychain for an app profile.
    public var homePeer: any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.home-peer", account: name)
        case .development: FileItem(file: directory.appendingPathComponent("home-peer"))
        }
    }

    /// Kept by the Mac download while it holds this account outside the App
    /// Sandbox (docs/mac-download.md), in the Keychain group a sandboxed Peel
    /// with the same bundle ID shares. Such a Peel finds the words with no
    /// database of its own beside them, and stops on it instead of taking
    /// them for leftovers (`SandboxedData.heldOutside`).
    public var heldOutsideSandbox: any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.outside-sandbox", account: name)
        case .development: FileItem(file: directory.appendingPathComponent("held-outside-sandbox"))
        }
    }

    /// The person's own servers (`ServerList`): which there are, and whose each app is.
    public var servers: any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.servers", account: name)
        case .development: FileItem(file: directory.appendingPathComponent("servers"))
        }
    }

    /// Where an item of the server `id` is. The first one's id is empty: its
    /// items are where they were when Peel knew one server. No name has a "/" (`init`).
    private func account(of id: String) -> String { id.isEmpty ? name : "\(name)/\(id)" }
    private func file(_ item: String, of id: String, _ ending: String = "") -> URL {
        directory.appendingPathComponent((id.isEmpty ? item : "\(item)-\(id)") + ending)
    }

    /// One of the person's own servers (PeelAgent's `KeptServer`,
    /// docs/server-tunnel.md): this Mac's key for the tunnel to it, and the
    /// code the server gave. In the Keychain for an app profile.
    public func server(_ id: String) -> any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.server", account: account(of: id))
        case .development: FileItem(file: file("server", of: id))
        }
    }

    /// The key of a server set up from this Mac (docs/server-setup.md): whose
    /// approval counts there, for that one server, used only after Touch ID
    /// or the passcode.
    public func serverOwner(_ id: String) -> any ApprovalKeeper {
        switch kind {
        case .app: KeychainApprovalKey(service: "dev.peel.server-owner", account: account(of: id))
        case .development: FileApprovalKey(file: FileItem(file: file("server-owner", of: id)), checker: SystemBiometricChecker())
        }
    }

    /// What Peel keeps of setting it up (`ServerSetup`): no secret, but it
    /// says whose key the server obeys, so it is kept where the keys are.
    public func serverSetup(_ id: String) -> any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.server-setup", account: account(of: id))
        case .development: FileItem(file: file("server-setup", of: id))
        }
    }

    /// The app's file while a server is being set up.
    public func serverApp(_ id: String) -> URL { file("server-app", of: id, ".zip") }

    /// The strut boxes this account's key is linked to (`BoxLink`, strut's
    /// plans/people-and-hosts.md §2.1): each box's address, the member and
    /// their token. In the Keychain for an app profile, in an item of their
    /// own, renewed while the Mac is locked too. The account's own, so it
    /// goes with the account (`delete`).
    public var boxes: any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.boxes", account: name,
                                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        case .development: FileItem(file: directory.appendingPathComponent("boxes"))
        }
    }

    /// Two-factor authenticator secrets (`AuthenticatorVaultData`): in the
    /// data-protection Keychain (`WhenUnlockedThisDeviceOnly`, never synced to
    /// iCloud) for an app profile, or an owner-only file beside the words for
    /// a development profile. Never written to SQLite; wiped on `delete()`.
    public var authenticator: any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.authenticator", account: name,
                                accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        case .development: FileItem(file: directory.appendingPathComponent("authenticator"))
        }
    }

    /// The key that approves a server's requests (`ApprovalKeeper`,
    /// docs/strut-run.md): made here, this device's only, nothing to do
    /// with the twelve words, and used only after Touch ID, Face ID or the passcode.
    public var approvalKey: any ApprovalKeeper {
        switch kind {
        case .app: KeychainApprovalKey(service: "dev.peel.approval", account: name)
        case .development: FileApprovalKey(file: FileItem(file: directory.appendingPathComponent("approval-key")),
                                           checker: SystemBiometricChecker())
        }
    }

    /// What Peel may approve on the person's private server `id` (`RunStore`).
    public func runStores(_ id: String) -> any SecretItem {
        switch kind {
        case .app: KeychainItem(service: "dev.peel.run-stores", account: account(of: id))
        case .development: FileItem(file: file("run-stores", of: id))
        }
    }

    /// Removes every server's items and the list of them, the list last: while
    /// one could not be removed, it still says where that is.
    func deleteServers() throws {
        let list: ServerList
        do { list = try ServerList.read(servers) } catch is DecodingError { list = .one }
        // The first one's may be there without it: this Mac's key, made before there was a code.
        for id in Set(list.servers.map(\.id) + [""]) {
            try server(id).delete()
            try serverOwner(id).delete()
            try serverSetup(id).delete()
            // What this device could approve with goes too: it is made again, never restored.
            try runStores(id).delete()
        }
        try approvalKey.delete()
        try servers.delete()
    }

    /// Where the agent's database lives, beside the account's.
    public var agentDatabase: URL { directory.appendingPathComponent("agent.sqlite") }

    /// Talk's saved conversations (PeelUI's `TalkHistoryStore`).
    public var talkHistory: URL { directory.appendingPathComponent("talk") }

    /// Where builds before 2026-12-30 kept them, for every account together:
    /// beside the `Peel` folder the profile is in (`Peel/<name>`, or a named
    /// development profile's `Peel/dev/<name>`). Nil for a profile anywhere
    /// else (`init(developmentAt:)`): Forget removes this folder, and must
    /// never reach outside the account's own.
    public var sharedTalkHistory: URL? {
        let parent = directory.deletingLastPathComponent()
        let peel = parent.lastPathComponent == "dev" ? parent.deletingLastPathComponent() : parent
        guard peel.lastPathComponent == "Peel" else { return nil }
        return directory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("talk_history")
    }

    public var hasAccount: Bool { secrets.hasMnemonic }

    public var requiresPIN: Bool { secrets.requiresPIN }

    public func loadMnemonic(pin: String) throws -> String {
        try secrets.loadMnemonic(pin: pin)
    }

    /// Checks a PIN without handing the words to the caller.
    public func verifyPIN(_ pin: String) throws {
        _ = try secrets.loadMnemonic(pin: pin)
    }

    /// The twelve words, for showing to their owner after the PIN. Slow (the
    /// PIN's key is derived on purpose slowly); call it off the main thread.
    public func words(pin: String) throws -> [String] {
        Engine.words(in: try secrets.loadMnemonic(pin: pin))
    }

    /// The balance the server last reported, read without the PIN, for
    /// before the account is open (the lock screen's Forget); nil if none
    /// was recorded or there is no database to read.
    public func storedBalanceMsat() -> UInt64? {
        guard Storage.exists(in: directory) else { return nil }
        return try? Storage(directory: directory, readOnly: true).balanceMsat()
    }

    /// Reseals the words under a new PIN. A wrong old PIN throws
    /// `SecretStoreFailure.wrongPIN` and changes nothing. Slow, like `words`.
    public func changePIN(from oldPIN: String, to newPIN: String) throws {
        guard requiresPIN else { throw PeelError("this profile has no PIN") }
        try secrets.changePIN(from: oldPIN, to: newPIN)
        rememberedPIN?.pinChanged(to: newPIN)
    }

    /// Removes the words and everything stored with them, the agent's key,
    /// strut's key, where Peel Home is, the boxes' links, an earlier build's
    /// Hive pairing and (for an app profile) the push key first. A failure to
    /// remove any is reported, and the database is then kept with them. Of the
    /// folders, last, each is tried.
    public func delete() throws {
        try agentCredential.delete()
        // The memory server #219 kept (an old strut key), if this Mac has it still.
        try? KeychainItem(service: "dev.peel.memory", account: name).delete()
        // The automation token #221 kept; strut is now handed one per launch.
        try? KeychainItem(service: "dev.peel.automations", account: name).delete()
        try strutKey.delete()
        try brain.delete()
        try homePeer.delete()
        try deleteServers()
        // The boxes' links are this account key's: a restore links again from the box.
        try boxes.delete()
        // Authenticator secrets live only in the hardware-backed item and go with the account.
        try authenticator.delete()
        // An earlier build's Hive pairing goes too: one that could not be removed is reported, as the rest.
        try deleteLegacyHive()
        #if canImport(Security)
        // The push key lives in the shared group, readable by the notification extension.
        if kind == .app { try SystemKeychainWiper().deleteAll(services: [FreshInstall.pushKeyService]) }
        #endif
        try biometrics?.turnOff()
        rememberedPIN?.forget()
        try secrets.deleteMnemonic()
        // After the words: while they are kept, a sandboxed Peel must still stop.
        try heldOutsideSandbox.delete()
        var failure: (any Error)?
        for folder in [sharedTalkHistory, directory].compactMap(\.self) where FileManager.default.fileExists(atPath: folder.path) {
            do { try FileManager.default.removeItem(at: folder) } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }
}
