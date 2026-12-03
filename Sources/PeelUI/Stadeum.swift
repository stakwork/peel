import Foundation
import Observation
import PeelCore

/// What a device does around its Stadeum pairing beyond keeping it: the
/// Mac puts the orgs on its strut as peers and hands their tokens to its
/// bridge (`MacStadeumHost`); the iPhone, with no strut, needs none of it.
@MainActor
public protocol StadeumHost: AnyObject {
    /// `link` is about to be kept in place of `kept` (a pairing or a
    /// renewal): what the host keeps per workspace drops what no longer
    /// holds. A throw keeps nothing.
    func stadeum(willKeep link: HiveLink, replacing kept: HiveLink?) throws
    /// `link` is kept; `changed`: its orgs are not those in use before
    /// (another set, or no longer revoked).
    func stadeum(kept link: HiveLink, changed: Bool)
    /// Stadeum no longer knows this device: the orgs' tokens stop being
    /// used now (`Stadeum.live` is empty).
    func stadeumRevoked()
    /// The person disconnected: `actor`'s orgs are let go, the kept item
    /// already deleted. A throw is said as the problem.
    func stadeumDisconnected(actor: String?) throws
}

/// The person's Stadeum workspaces on this device (Hive's device flow, the
/// person knows it as Stadeum; strut's specs/DESKTOP.md §2): paired once,
/// the credential and each org's token kept with the account
/// (`Profile.hive`, the Keychain for an app profile), renewed whenever due
/// while the account is open. One for the Mac and the iPhone alike
/// (`AppModel.stadeum`): the Mac's host puts the orgs on its strut
/// (`StadeumHost`); the iPhone opens an org's pages on that org's own strut
/// (`opening`; strut's specs/DESKTOP.md, "A device with no strut of its
/// own"). Also the apps listed, the workspaces' and on the Mac the person's
/// own (`readApps`).
@MainActor @Observable
public final class Stadeum {
    public enum Status: Equatable, Sendable {
        case off
        /// A code waiting for the person's yes in Stadeum.
        case pairing(HiveClient.Pairing)
        case connected
        /// Stadeum no longer knows this device (revoked, or never collected): connect again.
        case needsPairing
    }

    public private(set) var status = Status.off
    /// What is kept: the orgs, and those Stadeum gave no record for.
    public private(set) var link: HiveLink?
    /// The last thing that went wrong, in words; nil once something works.
    public var problem: String?
    /// A restored account has no pairing (none kept, or the one kept was
    /// another account's and let go): the rows say to connect again.
    /// Cleared by `connect`, `disconnect` and `dismissReconnectHint`.
    public private(set) var reconnectHint = false
    /// Stadeum answered 401 (`HiveLink.revokedAt`, kept): the orgs stay
    /// listed until paired again, but their tokens are no longer used (`live`).
    public var revoked: Bool { link?.revokedAt != nil }
    /// The apps listed: the person's own first, then the workspaces', each A–Z
    /// (`readApps`). Right after launch, a pinned workspace app may be one
    /// seeded from its kept record (`WorkspaceApp.refreshing`) until its
    /// workspace answers.
    public var apps: [WorkspaceApp] = []
    /// What is kept of the pinned workspace apps (`PinnedAppRecord`; minimal,
    /// in the account's encrypted settings): the same as the settings hold.
    public private(set) var pinnedRecords: [PinnedAppRecord] = []
    /// The ids of the apps the person pinned (`AppModel`: the sidebar layout's).
    @ObservationIgnored public var pinnedIDs: @MainActor () -> [String] = { [] }
    /// Keeps `records` in the account's settings (`AppModel`); nil with none open.
    @ObservationIgnored public var saveRecords: (@MainActor ([PinnedAppRecord]) -> Void)?
    /// What the device's host does beyond keeping the pairing; none on the iPhone.
    @ObservationIgnored public weak var host: (any StadeumHost)?

    /// The orgs in use: none once revoked.
    public var live: [HivePeer] { revoked ? [] : link?.peers ?? [] }
    /// Whether Stadeum knows the person's Sphinx account (`identify`): a
    /// tribe that tells Jamie who is speaking runs their `@jamie` as them.
    public var identified: Bool { link?.identified == true }
    /// What the Stadeum rows say once it is.
    public static let identifiedLine = String(localized: "Hive knows your Sphinx account: in a tribe where Jamie knows who is speaking, your @jamie runs as you.", table: "Shared")
    /// This account's proof of its Sphinx key, signed by its engine
    /// (`AppModel`); nil while it has none open. A test's stand-in.
    @ObservationIgnored public var sphinxProof: (@MainActor () async throws -> SphinxProof?)?
    /// Called as the account opens with a pairing in use (`open`), once
    /// what it kept is read: `AppModel` marks Jamie, once connected, in
    /// each tribe where it does not know who is speaking (`markLinkedJamies`).
    @ObservationIgnored public var opened: (@MainActor () -> Void)?
    /// Whether a read of `apps` is under way.
    public private(set) var readingApps = false
    /// The workspaces whose apps the last read could not read, by peer id:
    /// what they listed before is kept.
    public private(set) var unreadApps: [String] = []
    /// Whether an account is open (`open`): pairing needs one.
    public var isOpen: Bool { profile != nil }

    @ObservationIgnored private var profile: Profile?
    /// The account was restored (`accountRestored`) before it opened here: `open` says so if it finds no pairing.
    @ObservationIgnored private var restoredBeforeOpen = false
    @ObservationIgnored private var pairing: Task<Void, Never>?
    @ObservationIgnored private var renewing: Task<Void, Never>?
    @ObservationIgnored private var appsReading: Task<Void, Never>?
    /// The `key` the read under way was started with (`readApps`), nil for none.
    @ObservationIgnored private var appsReadingKey: String?
    /// Telling Stadeum the Sphinx account (`identify`), and for which pairing (its credential).
    @ObservationIgnored private var identifying: (task: Task<Void, Never>, credential: String)?
    /// The pairings (by credential) whose Sphinx account was asked about as
    /// the account opened (`open`), this run of Peel: the iPhone opens it at
    /// every unlock, and a launch asks once. Kept across `reset`.
    @ObservationIgnored private var identifiedAtOpen: Set<String> = []
    /// The pairing's wait for its next poll, which `cameToFront` cuts short.
    @ObservationIgnored private var nap: Task<Void, Never>?
    /// Peel came to the front while a pairing's poll was in flight: its next wait is skipped.
    @ObservationIgnored private var pollSoon = false
    /// Counts resets: a pairing, renewal or read begun before the last one
    /// keeps nothing and says nothing (the account closed, or Disconnect).
    @ObservationIgnored private var generation = 0
    /// The Hive a profile pairs with (`HiveClient(for:)`); a test's stand-in.
    @ObservationIgnored var client: (Profile) -> HiveClient = { HiveClient(for: $0) }

    public init() {}

    // MARK: - The pairing

    /// The account opened: what it kept, renewed whenever due while it
    /// stays open, and with `renewNow` at once too (the Mac, as its agent
    /// opens, so a Mac revoked in Stadeum says so; the iPhone, which opens
    /// it at every unlock, waits until it is due).
    public func open(_ profile: Profile, renewNow: Bool = true) {
        close()
        self.profile = profile
        do {
            link = try HiveLink.read(from: profile.hive)
        } catch {
            problem = PeelError.noted(error, couldNot: String(localized: "read your Hive connection", table: "Shared"))
        }
        let restored = restoredBeforeOpen
        restoredBeforeOpen = false
        guard let link else {
            if restored { reconnectHint = true }
            return
        }
        status = revoked ? .needsPairing : .connected
        keepRenewed(now: renewNow)
        dropIfAnotherAccounts()
        seedApps()
        guard !revoked else { return }
        // Off the launch's path: a pairing made before Peel told Stadeum its Sphinx account is identified now.
        // One with no account recorded is asked too, so `identify` records it.
        if link.identified != true || link.sphinxPubkey == nil, identifiedAtOpen.insert(link.credential).inserted { identify() }
        opened?()
    }

    /// The account was restored from its words (`AppModel.restoreAccount`):
    /// with no pairing to show for it, the rows say to connect again. Its
    /// pairing, if kept, is let go once it is known to be another account's.
    public func accountRestored() {
        guard isOpen else {
            restoredBeforeOpen = true
            return
        }
        if link == nil { reconnectHint = true }
        dropIfAnotherAccounts()
    }

    /// The hint's line put away.
    public func dismissReconnectHint() { reconnectHint = false }

    /// Lets the pairing go if it was recorded for another Sphinx account
    /// than the one open (`HiveLink.belongs`): the kept item deleted and the
    /// host told, as for `disconnect`. Not known to differ, it stays.
    private func dropIfAnotherAccounts() {
        guard let link, link.sphinxPubkey != nil, let sphinxProof else { return }
        let generation = generation
        Task {
            guard let pubkey = (try? await sphinxProof())?.pubkey,
                  generation == self.generation, let kept = self.link, !kept.belongs(to: pubkey) else { return }
            disconnect()
            reconnectHint = true
        }
    }

    /// The account closed (on the iPhone, locked too): everything let go,
    /// the person's own apps kept. `open` reads it again.
    public func close() {
        reset()
        profile = nil
    }

    /// Connect Stadeum: a code to approve in Stadeum, naming this device
    /// `name`, polled until the person answers there or it runs out.
    public func connect(as name: String) {
        guard let profile else { return }
        pairing?.cancel()
        problem = nil
        reconnectHint = false
        pollSoon = false
        let client = client(profile)
        let generation = generation
        pairing = Task {
            do {
                // When the code runs out, by this device's clock: no later than Hive's.
                let asked = Date()
                let pairing = try await client.start(name: name)
                // Cancelled while Stadeum answered: its code is never shown.
                try Task.checkCancellation()
                status = .pairing(pairing)
                let deadline = asked.addingTimeInterval(TimeInterval(pairing.expiresIn))
                switch try await client.answer(to: pairing, name: name, until: deadline,
                                               wait: { await self.napUntilNextPoll($0) }) {
                case .pending:
                    return
                case .denied:
                    settle(String(localized: "It was turned down in Hive.", table: "Shared"))
                case .expired:
                    // Approved or not, Peel collects it only once it is back in front.
                    let minutes = Formatting.count(max(1, (pairing.expiresIn + 59) / 60), .minute)
                    settle(Date() >= deadline
                        ? String(localized: "The code ran out before pairing finished. Connect again, then approve it in Hive and come back to Peel within \(minutes).", table: "Shared")
                        : String(localized: "Hive no longer has this code, so pairing didn't finish. Connect again.", table: "Shared"))
                case .paired(let link):
                    // Cancelled, or the account closed, while Stadeum answered: nothing kept.
                    guard !Task.isCancelled, generation == self.generation else { return }
                    // Recorded now, with the account that paired: `identify` may not get to it (Stadeum without the route).
                    var paired = link
                    if let sphinxProof { paired.sphinxPubkey = (try? await sphinxProof())?.pubkey ?? paired.sphinxPubkey }
                    guard !Task.isCancelled, generation == self.generation else { return }
                    try keep(paired)
                    status = .connected
                    keepRenewed(now: false)
                    // The pairing's answer does not say whether Hive knows the person's Sphinx account.
                    identify()
                }
            } catch is CancellationError {
            } catch {
                settle(PeelError.noted(error, couldNot: String(localized: "connect Hive", table: "Shared")))
            }
        }
        /// Ends this pairing with `problem`, unless it was cancelled: a newer one may be under way.
        func settle(_ problem: String) {
            guard !Task.isCancelled, generation == self.generation else { return }
            self.pairing = nil
            status = link == nil ? .off : .needsPairing
            self.problem = problem
        }
    }

    public func cancelPairing() {
        pairing?.cancel()
        pairing = nil
        status = link == nil ? .off : .needsPairing
    }

    /// Disconnect: the credential and the tokens gone from this device, and
    /// the host lets go of the orgs. Stadeum keeps the device until it is
    /// revoked there, and its tokens age out in a week.
    public func disconnect() {
        guard let profile else { return }
        let actor = link?.actor
        reset()
        forgetPinnedRecords()
        reconnectHint = false
        var failed: (any Error)?
        do { try profile.hive.delete() } catch { failed = error }
        do { try host?.stadeumDisconnected(actor: actor) } catch { failed = failed ?? error }
        if let failed { problem = PeelError.noted(failed, couldNot: String(localized: "forget the Hive connection", table: "Shared")) }
    }

    /// Peel came back to the front: a pairing under way polls Hive now (the
    /// person likely just approved it there, on the iPhone in Safari), and
    /// the workspaces are renewed if due.
    public func cameToFront() {
        if case .pairing = status {
            // Waiting: woken now. Polling: the next wait is skipped.
            if let nap { nap.cancel() } else { pollSoon = true }
        }
        renewIfDue()
    }

    /// The pairing's wait between polls: none when Peel has just come to the front.
    private func napUntilNextPoll(_ duration: Duration) async {
        if pollSoon {
            pollSoon = false
            return
        }
        let nap = Task<Void, Never> { try? await Task.sleep(for: duration) }
        self.nap = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
        if self.nap == nap { self.nap = nil }
    }

    /// Renews now if due: Peel back in front (`cameToFront`), where the
    /// hourly look may have slept through its turn.
    func renewIfDue() {
        guard let link, link.revokedAt == nil, link.due() else { return }
        keepRenewed(now: true)
    }

    /// Re-reads Hive's peers now, whatever their age (the Refresh button).
    public func refreshNow() async {
        guard let link, link.revokedAt == nil else { return }
        await renew(link)
    }

    /// Re-reads Hive's peers when older than `age` (a picker opening).
    public func refreshIfOlder(than age: TimeInterval = HiveClient.openMaxAge) async {
        guard let link, link.revokedAt == nil, link.stale(after: age) else { return }
        await renew(link)
    }

    /// Renews whenever due, looking every few minutes while the account is open,
    /// and `now` too.
    private func keepRenewed(now: Bool) {
        renewing?.cancel()
        let generation = generation
        renewing = Task {
            var first = now
            while !Task.isCancelled, generation == self.generation {
                // A revoked device's credential answers nothing but 401: it waits to be paired again.
                if let link, link.revokedAt == nil, first || link.due() { await renew(link) }
                first = false
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func renew(_ link: HiveLink) async {
        let generation = generation
        do {
            let renewed = try await HiveClient(hive: link.hive).renew(link)
            // Closed, disconnected or paired again meanwhile: nothing of it is kept or said.
            guard !Task.isCancelled, generation == self.generation, self.link?.credential == link.credential else { return }
            guard var renewed else {
                // Revoked in Stadeum: its tokens may still work until they expire, so they stop
                // being used now, and after a restart or an unlock too (kept with the link).
                var revokedLink = link
                revokedLink.revokedAt = Date()
                if let profile { try? revokedLink.write(to: profile.hive) }
                self.link = revokedLink
                // No longer in use: what was kept of its apps goes too.
                forgetPinnedRecords()
                apps = apps.filter { $0.peer == nil }
                // A pairing under way (Connect again) keeps its code on the screen.
                if case .pairing = status {} else { status = .needsPairing }
                host?.stadeumRevoked()
                return
            }
            // A refusal heard while it was asked stands: that key is not asked about again.
            renewed.sphinxRefused = renewed.sphinxRefused ?? self.link?.sphinxRefused
            try keep(renewed)
            if renewed.identified == false { identify() }
        } catch is CancellationError {
        } catch {
            // Tried again shortly; the tokens last a week.
            guard generation == self.generation, self.link?.credential == link.credential else { return }
            problem = PeelError.noted(error, couldNot: String(localized: "renew your Hive workspaces", table: "Shared"))
        }
    }

    /// Keeps `link` (the Keychain first), and tells the host.
    private func keep(_ link: HiveLink) throws {
        guard let profile else { return }
        let kept = self.link
        try host?.stadeum(willKeep: link, replacing: kept)
        try link.write(to: profile.hive)
        let changed = revoked || kept?.peers != link.peers
        // Paired again (perhaps as another person): what Hive said of the old pairing's tribes is not this one's.
        if kept?.credential != link.credential || kept?.actor != link.actor { forgetJamie() }
        self.link = link
        problem = nil
        host?.stadeum(kept: link, changed: changed)
    }

    /// Tells Stadeum this account's Sphinx key (`HiveClient.registerSphinx`),
    /// so a tribe that tells Jamie who is speaking runs the person's
    /// `@jamie` as them (docs/hive-tribes.md, "Who is asking"): after a
    /// pairing, once a launch while Stadeum is not known to know it, and
    /// after each renewal that says it does not. Never in the pairing's or
    /// the launch's way. A Stadeum without the route yet is asked again
    /// next time, as is one that fails; a refusal (the key is another
    /// person's, or the person has another) is said once, and that key is
    /// not asked about again on this pairing.
    private func identify() {
        guard let link, !revoked, let sphinxProof else { return }
        // One at a time for a pairing: a launch and the renewal it starts may both ask.
        if let identifying {
            if identifying.credential == link.credential { return }
            identifying.task.cancel()
        }
        let generation = generation
        let task = Task {
            defer { if self.identifying?.credential == link.credential { identifying = nil } }
            do {
                guard let proof = try await sphinxProof(), (self.link ?? link).sphinxRefused?.pubkey != proof.pubkey else { return }
                let said = try await HiveClient(hive: link.hive).registerSphinx(link, proof: proof)
                // Closed, disconnected or paired again meanwhile: nothing of it is kept or said.
                guard !Task.isCancelled, generation == self.generation, var current = self.link,
                      current.credential == link.credential, let profile else { return }
                switch said {
                case .notYet: return
                case .linked:
                    current.identified = true
                    current.sphinxPubkey = proof.pubkey
                case .refused(let reason): current.sphinxRefused = SphinxRefusal(pubkey: proof.pubkey, reason: reason)
                }
                try current.write(to: profile.hive)
                self.link = current
                if case .refused(let reason) = said { problem = reason }
            } catch {
                // Asked again at the next launch or renewal that finds it unknown.
            }
        }
        identifying = (task, link.credential)
    }

    private func reset() {
        generation += 1
        pairing?.cancel()
        renewing?.cancel()
        appsReading?.cancel()
        identifying?.task.cancel()
        pairing = nil
        renewing = nil
        appsReading = nil
        appsReadingKey = nil
        identifying = nil
        nap = nil
        pollSoon = false
        readingApps = false
        unreadApps = []
        // The workspaces' apps go with the pairing; the person's own stay (`close`).
        apps = apps.filter { $0.peer == nil }
        status = .off
        link = nil
        problem = nil
        forgetJamie()
        // The workspaces' go with them; the person's own are not Stadeum's.
        apps.removeAll { $0.peer != nil }
    }

    // MARK: - Calls with Jamie

    /// A call with Jamie in it for `peer`'s workspace: the link Hive makes
    /// for this device's person (`HiveClient.startCall`, docs/hive-calls.md).
    public func callLink(on peer: HivePeer) async throws -> String {
        guard let link, !revoked, live.contains(where: { $0.id == peer.id }) else {
            throw PeelError(String(localized: "Connect Hive to call with Jamie from \(peer.name).", table: "Shared"))
        }
        return try await HiveClient(hive: link.hive).startCall(link, workspace: peer.id)
    }

    /// A ticket to join a call Hive made, as this device's person
    /// (`HiveClient.callTicket`, docs/hive-calls.md "Who is speaking"):
    /// Hive checks they may use the call's workspace. Throws when not
    /// connected, and for anything Hive does not answer with a ticket.
    public func callTicket(room: String, participantName: String, metadata: String?) async throws -> HiveCallTicket {
        guard let link, !revoked else { throw PeelError(String(localized: "Hive is not connected.", table: "Shared")) }
        return try await HiveClient(hive: link.hive).callTicket(
            link, room: room, participantName: participantName, metadata: metadata
        )
    }

    /// Takes Jamie out of the call in `room` (`HiveClient.removeJamie`,
    /// docs/hive-calls.md "Jamie leaves"). Throws when not connected, and
    /// for anything Hive does not answer with a 200.
    public func removeJamie(room: String) async throws {
        guard let link, !revoked else { throw PeelError(String(localized: "Hive is not connected.", table: "Shared")) }
        try await HiveClient(hive: link.hive).removeJamie(link, room: room)
    }

    // MARK: - Jamie in tribes

    /// Every tribe the person linked to an org, and Jamie's account, as
    /// Hive last said (`readJamieLinks`, docs/hive-tribes.md): nil until read.
    public private(set) var jamieLinks: JamieLinks?
    /// Why the last read of `jamieLinks` failed, in words; nil once one works.
    public private(set) var jamieProblem: String?
    @ObservationIgnored private var jamieReading: Task<JamieLinks?, Never>?
    @ObservationIgnored private var jamieReadAt: Date?
    /// Counts this device's links and unlinks: a read begun before one does
    /// not overwrite it (`readJamieLinks`).
    @ObservationIgnored private var jamieChanges = 0

    /// `tribe`'s link (its key), as Hive last said.
    public func jamieLink(of tribe: String) -> JamieLink? {
        jamieLinks?.tribes.first { $0.pubkey == tribe.lowercased() }
    }

    /// The workspace `tribe`'s Jamie answers from (a peer id), "" for none;
    /// nil until Hive has said. Hive's half of what a tribe's Jamie row shows
    /// picked (`AppModel.jamieChoices`).
    public func jamiePick(of tribe: String) -> String? {
        jamieLinks.map { _ in jamieLink(of: tribe)?.workspace ?? "" }
    }

    /// What Stadeum gives a tribe's Jamie row (`JamieChoices`, beside the
    /// boxes): the live orgs and what Hive last said, while it is connected;
    /// nil otherwise, when it offers nothing and is not waited for.
    public var jamieOrgs: JamieChoices.Orgs? {
        status == .connected ? JamieChoices.Orgs(live: live, links: jamieLinks) : nil
    }

    /// Whether a deliverable sent in a tribe opens here: on one of the
    /// person's own live workspaces, with their own token. Anyone in a tribe
    /// could have sent it (docs/hive-tribes.md, "Deliverables"), so what it
    /// names anywhere else does not open.
    public func opensFromTribe(_ handle: AgentArtifact.Handle) -> Bool {
        handle.peer.map { peer in live.contains { $0.id == peer } } ?? false
    }

    /// A workspace as the person reads it: a live one's name, else `@id`.
    public func workspaceName(_ id: String) -> String {
        live.first { $0.id == id }?.name ?? "@" + id
    }

    /// Reads which tribes have Jamie from Hive, unless read in the last
    /// `age` seconds; one read at a time, joined. Nil when there is no
    /// pairing in use or the read failed (`jamieProblem` says why).
    @discardableResult
    public func readJamieLinks(ifOlderThan age: TimeInterval = 0) async -> JamieLinks? {
        guard let link, !revoked else { return nil }
        if let jamieLinks, let at = jamieReadAt, Date().timeIntervalSince(at) < age { return jamieLinks }
        if let jamieReading { return await jamieReading.value }
        let generation = generation
        let changes = jamieChanges
        let reading = Task { () -> JamieLinks? in
            do {
                let read = try await HiveClient(hive: link.hive).jamieLinks(link)
                // Closed, disconnected or paired again meanwhile: nothing of it is kept.
                guard generation == self.generation, self.link?.credential == link.credential else { return nil }
                jamieProblem = nil
                // Linked or unlinked here while it was asked: older than what is kept, so the next read asks again.
                guard changes == jamieChanges else { return jamieLinks }
                jamieLinks = read
                jamieReadAt = Date()
                return read
            } catch {
                guard generation == self.generation, self.link?.credential == link.credential else { return nil }
                jamieProblem = PeelError.noted(error, couldNot: String(localized: "read which tribes have Jamie", table: "Shared"))
                return nil
            }
        }
        jamieReading = reading
        let read = await reading.value
        if jamieReading == reading { jamieReading = nil }
        return read
    }

    /// Links `tribe` to `peer`'s org (Jamie joins it and answers `@jamie`
    /// there, as this person), or with nil unlinks it (No Jamie). A throw
    /// is Hive's refusal in words (`HiveClient.linkTribe`), and changes
    /// nothing. An unlink Hive took answers Jamie's key when the tribe was
    /// this person's to unlink: the member whose mark goes with the link
    /// (`AppModel.setJamie`).
    @discardableResult
    public func setJamie(_ peer: HivePeer?, for tribe: Tribe) async throws -> String? {
        guard let link, !revoked else { throw PeelError(String(localized: "Connect Hive to add Jamie.", table: "Shared")) }
        let generation = generation
        let client = HiveClient(hive: link.hive)
        let key = tribe.pubkey.lowercased()
        if let peer {
            guard live.contains(where: { $0.id == peer.id }) else { throw PeelError(String(localized: "Connect Hive to add Jamie from \(peer.name).", table: "Shared")) }
            guard let host = tribe.host else { throw PeelError(String(localized: "This tribe's server isn't known here, so Jamie can't join it.", table: "Shared")) }
            let (jamie, linked) = try await client.linkTribe(link, workspace: peer.id, tribe: tribe.pubkey, host: host, name: tribe.name)
            guard generation == self.generation else { return nil }
            var links = jamieLinks ?? JamieLinks(jamie: jamie, tribes: [])
            links.jamie = jamie
            links.tribes.removeAll { $0.pubkey == key }
            links.tribes.append(linked)
            jamieLinks = links
            jamieChanges += 1
            jamieProblem = nil
            return nil
        }
        let wasLinked = jamieLink(of: tribe.pubkey) != nil ? jamieLinks?.jamie.pubkey : nil
        try await client.unlinkTribe(link, tribe: tribe.pubkey)
        guard generation == self.generation else { return nil }
        jamieLinks?.tribes.removeAll { $0.pubkey == key }
        jamieChanges += 1
        jamieProblem = nil
        return wasLinked
    }

    /// What Hive said of the tribes, let go: the account closed, or another pairing.
    private func forgetJamie() {
        jamieReading?.cancel()
        jamieReading = nil
        jamieReadAt = nil
        jamieLinks = nil
        jamieProblem = nil
        jamieChanges += 1
    }

    // MARK: - Opening an org's page

    /// How something opens on its org's own strut, for a device with no
    /// strut of its own, or why it does not.
    public enum Opening: Equatable {
        case page(OrgPageRequest)
        /// No Stadeum on this device, or Stadeum no longer knows it.
        case connectFirst
        /// An org this device holds no token for.
        case notPaired(String)
        /// On the brain's own strut, which only the Mac reaches.
        case onMac
    }

    /// How a deliverable from the agent's DM opens: on its org's strut.
    /// `title` is what the person calls it (the artifact's), for the page's title.
    public func opening(_ handle: AgentArtifact.Handle, title: String? = nil) -> Opening {
        handle.onOrg.map { opening($0, title: title) } ?? .onMac
    }

    /// How a workspace's app opens: on its own strut.
    public func opening(_ app: WorkspaceApp) -> Opening {
        app.peer.map { opening(OrgPage.app(app.name, on: $0), title: app.title) } ?? .onMac
    }

    /// What a tapped link does here: a Hive app link for a workspace this
    /// device has paired opens that app; one for a workspace it has not (or
    /// with Stadeum not connected) says to connect it first; any other link
    /// is not Peel's to open.
    public enum LinkTap: Equatable {
        case open(OrgPage, OrgPageRequest)
        /// The workspace's slug.
        case connectFirst(String)
        case notOurs
    }

    public func tap(_ url: URL, hive: URL = HiveClient.production) -> LinkTap {
        guard let page = OrgPage.hiveApp(url, hive: hive) else { return .notOurs }
        switch opening(page) {
        case .page(let request): return .open(page, request)
        case .connectFirst, .notPaired: return .connectFirst(page.peer)
        case .onMac: return .notOurs
        }
    }

    /// How an org's page opens: on its own strut.
    public func opening(_ page: OrgPage, title: String? = nil) -> Opening {
        guard let peer = live.first(where: { $0.id == page.peer }) else {
            return link == nil || revoked ? .connectFirst : .notPaired(page.peer)
        }
        guard let base = URL(string: peer.baseUrl), let url = page.url(on: base) else { return .notPaired(page.peer) }
        return .page(OrgPageRequest(url: url, token: peer.token, peer: peer.id, workspace: peer.name,
                                      title: title))
    }

    // MARK: - The apps

    /// Reads the apps again, all at once: `own`, the person's own (the
    /// Mac's strut; nil on the iPhone, which has none), and with
    /// `workspaces` each live workspace's pinned apps with `pinned` (the
    /// Mac through its strut, the iPhone on each org's own). A newer read
    /// replaces one under way, unless it would read less; what is not read,
    /// or cannot be, keeps what it last listed. `still` says, when the
    /// reads answer, whether what they read from is still in use (the Mac:
    /// the same strut). The list is published as each answer arrives, so a
    /// slow workspace never holds up the others; `readingApps` and
    /// `unreadApps` settle at the end. With a non-nil `key`, a read under
    /// way that reads the workspaces and was started with the same key is
    /// the read asked for: it is returned, not cut short and started again.
    /// The read, for a caller that waits for it (a pull to refresh); nil
    /// when one under way reads more.
    @discardableResult
    public func readApps(
        own: (@Sendable () async throws -> [WorkspaceApp])?,
        workspaces: Bool = true,
        key: String? = nil,
        pinned: @escaping @Sendable (HivePeer) async throws -> [WorkspaceApp],
        still: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never>? {
        // A read under way reads the workspaces too: not cut short for less.
        guard workspaces || appsReading == nil else { return nil }
        // The same read, already under way (it reads the workspaces: only such a read has a key).
        if workspaces, let key, let running = appsReading, appsReadingKey == key { return running }
        let peers = live
        appsReading?.cancel()
        let reading = workspaces ? peers : []
        readingApps = true
        appsReadingKey = workspaces ? key : nil
        appsReading = Task {
            // Done, unless a newer read took its place.
            defer {
                if !Task.isCancelled {
                    appsReading = nil
                    appsReadingKey = nil
                    readingApps = false
                }
            }
            // By peer, the person's own under nil; published as each answers (the person's own,
            // on Peel's strut, never waits for a workspace). A failure says whether access was lost.
            var read: [String?: Result<[WorkspaceApp], AppsReadFailure>] = [:]
            await withTaskGroup(of: (String?, Result<[WorkspaceApp], AppsReadFailure>).self) { group in
                if let own { group.addTask { (nil, await appsOutcome { try await own() }) } }
                for peer in reading {
                    group.addTask { (peer.id, await appsOutcome { try await pinned(peer) }) }
                }
                for await (peer, outcome) in group {
                    read[peer] = outcome
                    await publishApps(read, own: own != nil, peers: peers, still: still)
                }
            }
            // A newer read, or the source or the workspaces changed meanwhile: theirs, not this.
            guard !Task.isCancelled, still(), live.map(\.id) == peers.map(\.id) else { return }
            if workspaces {
                let unread = reading.map(\.id).filter { peer in
                    if case .success? = read[peer] { return false }
                    return true
                }
                if unreadApps != unread { unreadApps = unread }
                keepPinned(read: read, peers: peers)
            }
        }
        return appsReading
    }

    /// The list as far as `read` goes: a source read uses its new apps, one
    /// not yet read, or that did not answer, keeps what it last listed (a
    /// kept record, still `refreshing`, included); a workspace that refused
    /// (401, 403, 404: access lost) lists none. The person's own come first.
    /// Nothing if a newer read, or the source or the workspaces, changed meanwhile.
    private func publishApps(_ read: [String?: Result<[WorkspaceApp], AppsReadFailure>], own: Bool, peers: [HivePeer],
                             still: @MainActor () -> Bool) {
        guard !Task.isCancelled, still(), live.map(\.id) == peers.map(\.id) else { return }
        let sources: [String?] = (own ? [nil] : []) + peers.map(\.id)
        var kept: [WorkspaceApp] = []
        for peer in sources {
            switch read[peer] {
            case .success(let fresh)?:
                kept += fresh
            case .failure(let failure)? where peer != nil && failure.lostAccess:
                break
            default:
                kept += apps.filter { $0.peer == peer }
            }
        }
        let listed = WorkspaceApp.ownFirst(kept)
        if apps != listed { apps = listed }
    }

    // MARK: - Pinned apps' records

    /// Takes the records read from the account's settings and shows them,
    /// at once, as the pinned apps of the workspaces in use (`open` does too,
    /// when the pairing is read after them). Starts no read.
    public func seed(records: [PinnedAppRecord]) {
        pinnedRecords = records
        seedApps()
    }

    /// Lists the records of workspaces in use whose apps are not listed yet.
    private func seedApps() {
        let peers = Set(live.map(\.id))
        let seeded = pinnedRecords.compactMap { record -> WorkspaceApp? in
            guard let peer = record.peer, peers.contains(peer), !apps.contains(where: { $0.peer == peer }) else { return nil }
            return record.app
        }
        if !seeded.isEmpty { apps = WorkspaceApp.ownFirst(apps + seeded) }
    }

    /// After reads of the workspaces: the records follow what they answered
    /// (`PinnedAppRecord.reconcile`), kept when they changed.
    private func keepPinned(read: [String?: Result<[WorkspaceApp], AppsReadFailure>], peers: [HivePeer]) {
        var workspaces: [String: Result<[WorkspaceApp], AppsReadFailure>] = [:]
        for (peer, outcome) in read { if let peer { workspaces[peer] = outcome } }
        let records = PinnedAppRecord.reconcile(old: pinnedRecords, read: workspaces, pinnedIDs: pinnedIDs(),
                                                live: Set(peers.map(\.id)))
        save(records)
    }

    /// A pin or unpin (`AppModel.setPinned`): the records follow the pins.
    public func pinsChanged() {
        save(PinnedAppRecord.following(pins: pinnedIDs(), old: pinnedRecords, apps: apps))
    }

    /// The records gone, here and from the account's settings: Stadeum disconnected, or a workspace revoked.
    public func forgetPinnedRecords() {
        guard !pinnedRecords.isEmpty else { return }
        pinnedRecords = []
        saveRecords?([])
    }

    private func save(_ records: [PinnedAppRecord]) {
        guard records != pinnedRecords else { return }
        pinnedRecords = records
        saveRecords?(records)
    }

    /// Stops a read of the apps under way: what it read is not kept (only the pinned
    /// apps' minimal records are, once a read finishes: `keepPinned`).
    public func stopReadingApps() {
        appsReading?.cancel()
        appsReading = nil
        appsReadingKey = nil
        readingApps = false
    }
}

/// An org's page as a device with no strut opens it (`Stadeum.opening`):
/// strut's UI there showing one thing alone, with the person's token for
/// the org. The token is handed over twice and never in an address (strut's
/// specs/DESKTOP.md, "A device with no strut of its own"): as the first
/// request's bearer, which a swarm's gate wants for the page itself, and in
/// the page's own storage before its script runs, where strut's UI keeps
/// the key it sends on every call (`handOver`). Never described with its token.
public struct OrgPageRequest: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable {
    public let id = UUID()
    /// strut's UI showing it alone; no credential in it.
    public let url: URL
    /// The person's token for the org: never shown, logged or kept.
    public let token: String
    /// The org's peer id.
    public let peer: String
    /// The org as the person reads it.
    public let workspace: String
    /// The app's or artifact's own title, when it has one: what a sheet
    /// shows before the workspace. Not part of what makes two requests the same.
    public var title: String? = nil

    public var description: String { "org page on \(workspace)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["workspace": workspace]) }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }

    /// `url`'s origin as a page reads it (`location.origin`).
    public var origin: String { Self.origin(of: url) ?? "" }

    /// `url`'s origin as a page reads it: the scheme, the host in lower
    /// case, and a port only when not the scheme's own.
    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let port = url.port.flatMap { ($0 == 443 && scheme == "https") || ($0 == 80 && scheme == "http") ? nil : $0 }
        return "\(scheme)://\(host)" + (port.map { ":\($0)" } ?? "")
    }

    /// The folder strut's UI is served from (`/`, or a swarm's `/lab/`):
    /// `url`'s path, which `StrutUI.page` ends with its `/`.
    public var folder: String { url.path(percentEncoded: true) }

    /// Whether `other` is strut's: on `url`'s origin, in its UI's folder
    /// (a swarm's `/lab/` shares its host with other services).
    public func serves(_ other: URL) -> Bool {
        Self.origin(of: other) == origin && other.path(percentEncoded: true).hasPrefix(folder)
    }

    /// The request that loads it: the token as its bearer.
    public var request: URLRequest { request(to: url) }

    /// The request that loads it again where the page went (`current`, its
    /// web view's address: strut keeps an app's view there), when that is
    /// still strut's UI: as `request`, the token its bearer. Nil anywhere
    /// else (a file opened in place).
    public func request(at current: URL?) -> URLRequest? {
        guard let current, serves(current), StrutUI.isPage(current, in: folder) else { return nil }
        return request(to: current)
    }

    /// The app a link names (`StrutAppLink`: strut's page alone hands a link
    /// to another app to its host), one of this org's own, when the page it
    /// came from (`current`) shows one of the org's apps: never from a file,
    /// whose links an org or a model wrote and which is no app's. Nil for a
    /// link to anything else.
    public func appLink(_ other: URL, from current: URL?) -> StrutAppLink? {
        guard let current, shownApp(current) != nil, serves(other) else { return nil }
        return StrutAppLink(other, folder: folder, from: .org)
    }

    /// The org's app the page at `current` shows, as its address names it;
    /// nil for a file, or anything not this strut's UI.
    public func shownApp(_ current: URL) -> AgentArtifact.Handle? {
        serves(current) ? StrutAppLink(current, folder: folder, from: .org)?.app : nil
    }

    /// The request for `link`'s app alone on this org's strut, at the view
    /// it names, loaded as this page is.
    public func request(for link: StrutAppLink) -> URLRequest? {
        guard case .app(let app) = link.app, let there = StrutUI.page(on: url, "app", app, input: link.input) else { return nil }
        return request(to: there)
    }

    /// `link`'s app alone on this org's strut, at the view it names, as a
    /// page of its own loaded as this one is: Jamie's screen in a call
    /// (`Boxes.screen`).
    public func showing(_ link: StrutAppLink) -> OrgPageRequest? {
        guard case .app(let app) = link.app, let there = StrutUI.page(on: url, "app", app, input: link.input) else { return nil }
        return OrgPageRequest(url: there, token: token, peer: peer, workspace: workspace)
    }

    /// A file (`?artifact=`) or an app (`?app=`) of this strut's alone, as a
    /// page of its own loaded as this one is, named `title`: a box Jamie's
    /// deliverable in a tribe (`Boxes.page(showing:title:)`). Nil for any
    /// other handle.
    public func showing(_ shown: AgentArtifact.Handle, title: String) -> OrgPageRequest? {
        let there: URL?
        switch shown {
        case .file(let path): there = StrutUI.page(on: url, "artifact", path)
        case .app(let app): there = StrutUI.page(on: url, "app", app)
        case .box: there = nil
        }
        return there.map { OrgPageRequest(url: $0, token: token, peer: peer, workspace: workspace, title: title) }
    }

    /// An org's page (`OrgPage`: a file or an app, the hop naming the org
    /// taken off) on this strut alone, named `title`: a linked server's
    /// deliverable from the agent's DM (`Boxes.page(on:showing:title:)`).
    public func showing(_ page: OrgPage, title: String) -> OrgPageRequest? {
        page.url(on: url).map { OrgPageRequest(url: $0, token: token, peer: peer, workspace: workspace, title: title) }
    }

    private func request(to target: URL) -> URLRequest {
        var request = URLRequest(url: target)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// The script that hands the token to strut's UI (its `strut/apiKey`
    /// in `sessionStorage`), run before the page's own and only in its
    /// folder on the org's origin. The strings as JSON literals.
    public var handOver: String {
        let encoder = JSONEncoder()
        // No `/` escaped: the literals are a script's, never inside a tag.
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let literals = (try? encoder.encode([origin, folder, token])).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return """
        (() => { const [origin, folder, key] = \(literals);
          if (location.origin === origin && location.pathname.startsWith(folder)) {
            try { sessionStorage.setItem("strut/apiKey", key); } catch (e) {} } })();
        """
    }
}

extension WorkspaceApp {
    /// Where it comes from, as the person reads it: `@workspace`, a linked
    /// Stadeum server's short name (`BoxLink.title`, no `@`), Yours, or
    /// Built-in for one strut seeds.
    public var source: String {
        peer.map { "@\($0)" } ?? box.map { BoxLink.title(of: $0) } ?? (builtIn ? Self.builtInSource : Self.yours)
    }
    public static let yours = String(localized: "Yours", table: "Shared")
    public static let builtInSource = String(localized: "Built-in", table: "Shared")

    /// Under its title and at its card's foot: `@workspace · v14`, the
    /// source when asked (several sources listed).
    public func caption(showsSource: Bool) -> String? {
        let parts = [showsSource ? source : nil, version].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Whether a search for `query` finds it: in its title, what it is for,
    /// or where it comes from (`@workspace`, Yours).
    public func matches(_ query: String) -> Bool {
        [title, about ?? "", source].contains { ChatSections.matches($0, query: query) }
    }

    /// The sources `apps` come from, as the person reads them: Yours first
    /// when any is the person's own, then Built-in when strut seeds any,
    /// then each workspace's `@peer` A–Z, then each linked server's name A–Z.
    public static func sources(of apps: [WorkspaceApp]) -> [String] {
        let peers = Set(apps.compactMap(\.peer)).sorted().map { "@\($0)" }
        let own = [yours, builtInSource].filter { name in apps.contains { $0.isOwn && $0.source == name } }
        let servers = Set(apps.filter { $0.box != nil }.map(\.source)).sorted()
        return own + peers + servers
    }

    /// `apps` from `source` (all when nil) that a search for `query` finds,
    /// in their order.
    public static func filter(_ apps: [WorkspaceApp], query: String, source: String?) -> [WorkspaceApp] {
        apps.filter { (source == nil || $0.source == source) && $0.matches(query) }
    }
}

/// What a read of apps came to: the apps, or why not (`AppsReadFailure`).
private func appsOutcome(_ read: @Sendable () async throws -> [WorkspaceApp]) async -> Result<[WorkspaceApp], AppsReadFailure> {
    do { return .success(try await read()) } catch { return .failure(AppsReadFailure(error)) }
}
