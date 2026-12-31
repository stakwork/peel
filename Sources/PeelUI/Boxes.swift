import Foundation
import Observation
import PeelCore
import PeelDiagnostics

/// The strut boxes this account is linked to (strut's
/// plans/people-and-hosts.md §2.1; `BoxLink`), one model for the Mac and the
/// iPhone alike (`AppModel.boxes`): a box's `peel://strut/link` waits for
/// the person's yes (`BoxWords.title`), is signed with the
/// account's key and kept (`Profile.boxes`), its token renewed by signing
/// again about daily while the account is open.
/// A box whose member removed the link (`403 not_linked`) is let go and
/// said once. Opening one shows its own strut UI as the member, where its
/// apps are listed and opened (`home(of:)`), as does a deliverable its
/// Jamie posts in a tribe (`page(showing:title:)`); Apps lists them too,
/// each opened alone as the member (`apps`, `readApps`,
/// `page(of:app:title:)`; docs/box-apps.md). A box's own Jamie answers in
/// the tribes the person adds there (`places`, `addJamie`, `removeJamie`;
/// docs/jamie-tribes.md, "From a box"), joins group calls the person
/// starts with it, encrypted (`calls`, `startCall`, `callTicket`;
/// docs/jamie-calls.md, "From a box"), and takes Talk calls (`talkHomes`,
/// `talk`; docs/box-talk.md). Its proposals are read and decided there as
/// its member (`proposals(on:_:)`, docs/box-proposals.md). A token the box
/// no longer takes is renewed once before any of these gives up (`asMember`).
@MainActor @Observable
public final class Boxes {
    /// The boxes linked, in the order they were linked.
    public private(set) var links: [BoxLink] = []
    /// A box's link waiting for the person's yes (`take`).
    public private(set) var asking: BoxLinkOffer?
    /// The link being signed and posted, after the person's yes (`accept`).
    public private(set) var linking: BoxLinkOffer?
    /// The last thing that went wrong, in words; nil once something works.
    public var problem: String?
    /// A box let go because its member removed the link there: said once.
    public var notice: String?
    /// What each box last said of Jamie for this person (`readPlaces`), by
    /// its address: absent until read. Never kept on disk.
    public private(set) var places: [URL: BoxPlaces] = [:]
    /// Why the last read of a box's places failed, in words, by its address;
    /// gone once one works.
    public private(set) var placesProblems: [URL: String] = [:]
    @ObservationIgnored private var placesReadAt: [URL: Date] = [:]
    @ObservationIgnored private var placesReading: [URL: Task<Void, Never>] = [:]
    /// Counts this device's adds and removes on each box: a read begun
    /// before one does not overwrite it (`readPlaces`).
    @ObservationIgnored private var placesChanges: [URL: Int] = [:]
    /// The tribes added on each box from this device this session, with the
    /// Jamie key the box answered then (`addJamie`): the only box Jamies
    /// Peel approves unasked (`jamiesAdded`).
    @ObservationIgnored private var added: [URL: [String: String]] = [:]
    /// What each box last said of its group calls (`readCalls`), by its
    /// address: absent until read. Never kept on disk.
    public private(set) var calls: [URL: BoxCalls] = [:]
    @ObservationIgnored private var callsReadAt: [URL: Date] = [:]
    @ObservationIgnored private var callsReading: [URL: Task<Void, Never>] = [:]
    /// What each box last listed to its member (`readApps`), by its
    /// address: absent until read. Never kept on disk.
    public private(set) var apps: [URL: [WorkspaceApp]] = [:]
    /// The boxes whose last read of their apps got no answer (offline, a
    /// timeout, a 5xx), by address: what they listed before is kept.
    public private(set) var unreadApps: [URL] = []
    @ObservationIgnored private var appsReading: [URL: Task<Void, Never>] = [:]
    /// The box whose Jamie is in each call, as this device knows it: the
    /// box it asked in (`startCall`), or the one that gave the person's
    /// ticket (`callTicket`); and Jamie's LiveKit identity there, when the
    /// box said it. Only that participant's screen may be that box's app.
    @ObservationIgnored private var inCall: [CallKey: (box: URL, jamie: String?)] = [:]
    /// The renewal under way for each box (`renewOnce`).
    @ObservationIgnored private var renewals: [URL: Task<BoxLink?, any Error>] = [:]
    /// The profile picture sync under way for each box (`pushPhoto`).
    @ObservationIgnored private var photoSyncing: [URL: Task<Void, Never>] = [:]
    /// The notifications being turned on or off on each box, and to what (`setNotify`).
    private var notifying: [URL: Bool] = [:]
    /// Those changes themselves, the last for each box: Forget waits for one under way.
    @ObservationIgnored private var notifyTasks: [URL: Task<Void, Never>] = [:]
    /// What each box has of this phone, as told since the account opened (`registerPhone`).
    @ObservationIgnored private var notified: [URL: BoxPhone] = [:]
    /// This phone, for a server's notifications; nil where none show (the Mac). `true` is the
    /// person turning them on: it may ask them to allow notifications, and throws why there are none.
    @ObservationIgnored public var phone: (@MainActor (_ turningOn: Bool) async throws -> BoxPhone?)?
    /// Signs a box's challenge with the open account's key
    /// (`Engine.signBoxLink`); nil while no account is open.
    @ObservationIgnored public var sign: (@Sendable (BoxChallenge) async throws -> VisitorSignature)?
    /// The open account's own name (its alias), sent with a link.
    @ObservationIgnored public var accountName: (@MainActor () -> String?)?
    /// The open account's own profile picture URL, synced to boxes with `syncPhoto` enabled.
    @ObservationIgnored public var accountPhotoURL: (@MainActor () -> String?)?
    /// Called after a link is kept (linked, renewed), forgotten or let go,
    /// never as the account opens or closes: the Mac puts the servers on its
    /// strut again (docs/box-agent-peer.md).
    @ObservationIgnored public var linksChanged: (@MainActor () -> Void)?

    @ObservationIgnored private var profile: Profile?
    /// What the account kept could not be read: nothing is written over it
    /// (a new link would replace every box kept) until it is read again.
    @ObservationIgnored private var unreadable = false
    /// Whether the kept links were read: false while they could not be, when
    /// `links` is empty though boxes may be linked (`open`).
    public var readsLinks: Bool { !unreadable }
    @ObservationIgnored private var renewing: Task<Void, Never>?
    /// Counts closes: what was begun before the last one keeps and says nothing.
    @ObservationIgnored private var generation = 0

    public init() {}

    /// Whether an account is open (`open`): linking needs one.
    public var isOpen: Bool { profile != nil }

    /// The account opened: what it kept, renewed whenever due while it stays open.
    public func open(_ profile: Profile) {
        // Why a link opened before the account did was refused, still said.
        let said = self.profile == nil ? problem : nil
        close()
        self.profile = profile
        problem = said
        do {
            links = try BoxLink.read(from: profile.boxes)
        } catch {
            unreadable = true
            problem = PeelError.noted(error, couldNot: String(localized: "read your linked Stadeum servers", table: "Shared"))
        }
        keepRenewed()
    }

    /// The account closed: its boxes let go here, read again when it opens.
    /// A link waiting for a yes stays: one opened while Peel was locked waits for it.
    public func close() {
        generation += 1
        renewing?.cancel()
        renewing = nil
        profile = nil
        unreadable = false
        links = []
        renewals = [:]
        forgetReads(of: nil)
        inCall = [:]
        linking = nil
        problem = nil
        notice = nil
    }

    // MARK: - Linking

    /// A box's `peel://strut/link?…`: it waits for the person's yes, unless
    /// Peel will not sign it (`BoxLinkOffer.problem`), which is said instead.
    public func take(_ offer: BoxLinkOffer) {
        problem = nil
        notice = nil
        // With no account open yet, whether this machine's address may be linked is asked again at the yes.
        if let refusal = offer.problem(allowsLoopback: profile.map { $0.kind == .development } ?? true) {
            asking = nil
            problem = refusal
            return
        }
        asking = offer
    }

    /// No to the waiting link: nothing is signed.
    public func decline() {
        asking = nil
    }

    /// Yes to the waiting link, taken at once (`asking` is nil from here):
    /// signed with the account's key and posted to the box, and the link it
    /// answers kept. A challenge is good once, so a refused one is not
    /// offered again: the box's Connect makes another. The work, for a
    /// caller that waits for it; nil when there was nothing to link.
    @discardableResult
    public func accept(syncPhoto: Bool = true) -> Task<Void, Never>? {
        guard let offer = asking else { return nil }
        asking = nil
        problem = refusal(of: offer)
        guard problem == nil else { return nil }
        notice = nil
        return Task {
            if let why = await link(offer, syncPhoto: syncPhoto) { problem = why }
        }
    }

    /// Why Peel can't link to a box now, in words; nil when it can.
    private func refusal(of offer: BoxLinkOffer) -> String? {
        if let busy = linking {
            return String(localized: "Peel is still linking to \(busy.host). Open the link from \(offer.host) again once it's done.", table: "Shared")
        }
        guard let profile, sign != nil else {
            return String(localized: "Unlock Peel to link it to \(offer.host).", table: "Shared")
        }
        guard !unreadable else {
            return String(localized: "Peel couldn't read the Stadeum servers it keeps, so it won't change them now. Quit and reopen Peel, then link again.", table: "Shared")
        }
        return offer.problem(allowsLoopback: profile.kind == .development)
    }

    /// Links to a box the person said yes to: the one asked about
    /// (`accept`), or the one a Stadeum server they just linked names next
    /// (`StadeumSignInController`). Why not, in words; nil once it's kept.
    func link(_ offer: BoxLinkOffer, syncPhoto: Bool = true) async -> String? {
        if let refusal = refusal(of: offer) { return refusal }
        guard let sign else { return nil }
        let generation = generation
        linking = offer
        let photoURL = currentPhotoURL
        defer { if generation == self.generation { linking = nil } }
        do {
            let signed = try await sign(offer.challenge)
            var link = try await BoxClient(box: offer.box).link(
                offer.challenge, signed: signed, name: accountName?(), photoURL: photoURL, syncPhoto: syncPhoto
            )
            guard generation == self.generation else { return nil }
            // Linked again: this phone goes with it, maybe to another member there.
            link.phone = self.link(at: link.url)?.phone
            notified[link.url] = nil
            try keep(link)
            registerPhone()
            // Its apps in Apps, as the member it is now linked as.
            readApps(of: link)
            // Whether its Jamie takes calls, read once: its Talk row shows without waiting for a screen to ask.
            _ = readCalls(of: link, ifOlderThan: 0)
            return nil
        } catch {
            guard generation == self.generation else { return nil }
            return PeelError.noted(error, couldNot: String(localized: "link Peel to \(offer.host)", table: "Shared"))
        }
    }

    // MARK: - Profile picture sync

    private var currentPhotoURL: String? { BoxLink.validPhotoURL(accountPhotoURL?()) }

    /// Enables or disables profile picture sync for `box`. Turning it on
    /// immediately pushes the current profile picture in the background.
    @discardableResult
    public func setSyncPhoto(_ enabled: Bool, for box: BoxLink) -> Task<Void, Never>? {
        guard var current = link(at: box.url) else { return nil }
        let wasEnabled = current.syncPhoto
        current.syncPhoto = enabled
        do {
            try keep(current, notifyPeers: false)
        } catch {
            problem = PeelError.noted(error, couldNot: String(localized: "update profile picture sync for \(box.title)", table: "Shared"))
            return nil
        }
        if !enabled {
            photoSyncing[box.url]?.cancel()
            photoSyncing[box.url] = nil
            return nil
        }
        let target = currentPhotoURL
        if !wasEnabled || current.syncedPhotoURL != target {
            return pushPhoto(to: current, photoURL: target)
        }
        return nil
    }

    /// Pushes the account's current profile picture (or `nil` when removed)
    /// to every linked box where `syncPhoto` is enabled and `syncedPhotoURL`
    /// differs from the current URL.
    @discardableResult
    public func syncPhotosIfNeeded() -> Task<Void, Never> {
        let target = currentPhotoURL
        let tasks = links.compactMap { box -> Task<Void, Never>? in
            guard box.syncPhoto, box.syncedPhotoURL != target else { return nil }
            return pushPhoto(to: box, photoURL: target)
        }
        return Task { for task in tasks { await task.value } }
    }

    @discardableResult
    private func pushPhoto(to box: BoxLink, photoURL: String?) -> Task<Void, Never> {
        photoSyncing[box.url]?.cancel()
        let generation = generation
        let normalized = BoxLink.validPhotoURL(photoURL)
        var task: Task<Void, Never>?
        task = Task {
            defer { if generation == self.generation, photoSyncing[box.url] == task { photoSyncing[box.url] = nil } }
            do {
                let outcome = try await asMember(box) { link in
                    try await BoxClient(box: link.url).setPhoto(link, photoUrl: normalized)
                }
                guard generation == self.generation, var current = link(at: box.url) else { return }
                switch outcome {
                case .updated:
                    guard current.syncPhoto else { return }
                    current.syncedPhotoURL = normalized
                    try? keep(current, notifyPeers: false)
                case .unlinked:
                    drop(current)
                case .unsupported:
                    break
                }
            } catch {
                guard generation == self.generation, !(error is CancellationError) else { return }
                Diagnostics.note(error: error)
            }
        }
        photoSyncing[box.url] = task
        return task ?? Task {}
    }

    /// Forget: the box's link and token gone from this device. The box keeps
    /// the link until its member removes it in Connect there.
    public func forget(_ box: BoxLink) {
        guard let profile else { return }
        let kept = links.filter { $0.url != box.url }
        do {
            try BoxLink.write(kept, to: profile.boxes)
            stopNotifications(from: links.filter { $0.url == box.url })
            links = kept
            forgetReads(of: box.url)
            problem = nil
            linksChanged?()
        } catch {
            problem = PeelError.noted(error, couldNot: String(localized: "forget \(box.title)", table: "Shared"))
        }
    }

    // MARK: - Notifications

    /// Whether `box` has notifications to turn on here: it sends them, and this device shows them.
    public func offersNotify(_ box: BoxLink) -> Bool {
        phone != nil && (box.notify || apps[box.url]?.contains { $0.name == BoxClient.alertsApp } == true)
    }

    /// Whether `box`'s notifications are on, or being turned on.
    public func notifies(_ box: BoxLink) -> Bool { notifying[box.url] ?? box.notify }

    /// Whether they are being turned on or off.
    public func isChangingNotify(_ box: BoxLink) -> Bool { notifying[box.url] != nil }

    /// Turns `box`'s notifications on this phone on or off. On is kept before the box is told, and
    /// goes only when the box says no: one that may have this phone stays on, to be told again or
    /// turned off. Off is kept once the box has it.
    @discardableResult
    public func setNotify(_ on: Bool, for box: BoxLink) -> Task<Void, Never>? {
        guard let phone, notifying[box.url] == nil, link(at: box.url) != nil else { return nil }
        let generation = generation
        notifying[box.url] = on
        problem = nil
        let task = Task {
            defer { if generation == self.generation { notifying[box.url] = nil } }
            do {
                if on {
                    guard let known = try await phone(true), generation == self.generation, link(at: box.url) != nil else { return }
                    try keep(known, for: box)
                    do {
                        try await tell(box, true, known)
                    } catch let refused as BoxClient.NotificationsRefused {
                        if generation == self.generation { try keep(nil, for: box) }
                        throw refused
                    }
                } else if let known = link(at: box.url)?.phone {
                    try await tell(box, false, known)
                    if generation == self.generation { try keep(nil, for: box) }
                }
            } catch {
                guard generation == self.generation, link(at: box.url) != nil, !(error is CancellationError) else { return }
                let why = (error as? BoxClient.NotificationsRefused)?.why ?? error
                problem = PeelError.noted(why, couldNot: String(localized: "change notifications from \(box.title)", table: "Shared"))
            }
        }
        notifyTasks[box.url] = task
        return task
    }

    /// Keeps `phone` as what `box` has of this one, if it is still linked.
    private func keep(_ phone: BoxPhone?, for box: BoxLink) throws {
        guard var current = link(at: box.url) else { return }
        current.phone = phone
        try keep(current, notifyPeers: false)
    }

    /// Tells every box whose notifications are on about this phone, once while the account is open
    /// and again when Apple gives it another token. One that can't be told now is tried within the hour.
    @discardableResult
    public func registerPhone() -> Task<Void, Never> {
        let generation = generation
        return Task {
            guard let known = try? await phone?(false) else { return }
            for box in links where box.notify && notified[box.url] != known && notifying[box.url] == nil {
                guard generation == self.generation else { return }
                do {
                    try await tell(box, true, known)
                    // Not one turned off meanwhile.
                    if generation == self.generation, let now = link(at: box.url)?.phone, now != known { try keep(known, for: box) }
                } catch { Diagnostics.note(error: error) }
            }
        }
    }

    private func tell(_ box: BoxLink, _ on: Bool, _ phone: BoxPhone) async throws {
        let generation = generation
        try await asMember(box) { try await BoxClient(box: $0.url).setNotifications(on, for: phone, as: $0) }
        if generation == self.generation { notified[box.url] = on ? phone : nil }
    }

    /// Asks `boxes` to forget this phone, as they are or the account is forgotten here, once a
    /// switch being turned there is done. It uses the token kept, or one renewed for this.
    @discardableResult
    func stopNotifications(from boxes: [BoxLink]) -> Task<Void, Never> {
        let turning = boxes.map { ($0, notifyTasks[$0.url]) }
        let sign = sign
        let known = phone
        return Task {
            await withTaskGroup(of: Void.self) { group in
                for (box, task) in turning where box.notify || task != nil {
                    group.addTask {
                        await task?.value
                        // One forgotten as it was being turned on has no phone kept yet.
                        var phone = box.phone
                        if phone == nil { phone = try? await known?(false) }
                        guard let phone else { return }
                        let client = BoxClient(box: box.url)
                        do {
                            try await client.setNotifications(false, for: phone, as: box)
                        } catch is BoxClient.TokenRefused {
                            guard let sign, case .renewed(let renewed)? = try? await client.renew(box, sign: sign) else { return }
                            try? await client.setNotifications(false, for: phone, as: renewed)
                        } catch {}
                    }
                }
            }
        }
    }

    /// The same for the account's every box, read again where they are let go (Peel is locked).
    func stopAllNotifications(of profile: Profile?) -> Task<Void, Never> {
        stopNotifications(from: links.isEmpty ? profile.flatMap { try? BoxLink.read(from: $0.boxes) } ?? [] : links)
    }

    // MARK: - Opening

    /// The box's own strut UI as its member, to open (`BoxLink.home`): its
    /// token checked first (`asMember`). Throws why it does not open.
    public func home(of box: BoxLink) async throws -> OrgPageRequest {
        try await asMember(box) { link in
            guard try await BoxClient(box: link.url).accepts(link) else { throw BoxClient.TokenRefused() }
            return link.home
        }
    }

    /// `call` as `box`'s member with the token kept. One the box no longer
    /// takes (a 401: `BoxClient.TokenRefused`, or a `StrutRefusal` of strut's
    /// proposals client) is renewed once and `call`
    /// made again; a box that no longer links the key (its renewal's `403
    /// not_linked`) is let go (`notice`). A 401 to the renewed token is said
    /// and the box kept: the renewal just proved the link, and a route that
    /// forwards another service's answer (the voice service's own 401 on a
    /// secret strut and it no longer share) answers it too.
    private func asMember<T>(_ box: BoxLink, _ call: (BoxLink) async throws -> T) async throws -> T {
        guard let kept = link(at: box.url) else {
            throw PeelError(String(localized: "Peel is no longer linked to \(box.title).", table: "Shared"))
        }
        do { return try await call(kept) } catch where Self.refusesToken(error) {}
        guard let renewed = try await renewOnce(kept) else { throw PeelError(Self.unlinked(kept)) }
        do {
            return try await call(renewed)
        } catch where Self.refusesToken(error) {
            throw PeelError(String(localized: "\(renewed.title) did not accept your sign-in", table: "Shared") + ".")
        }
    }

    /// Whether `error` is a box's 401: the token kept no longer taken.
    private static func refusesToken(_ error: any Error) -> Bool {
        error is BoxClient.TokenRefused || (error as? StrutRefusal)?.status == 401
    }

    /// `home(of:)`, or nil with why it does not open in `problem` (or `notice`, a box let go).
    public func page(of box: BoxLink) async -> OrgPageRequest? {
        let generation = generation
        do {
            let page = try await home(of: box)
            // Closed, or the box forgotten, meanwhile: its token is not handed on.
            return generation == self.generation && links.contains(where: { $0.url == box.url }) ? page : nil
        } catch {
            guard generation == self.generation, !(error is CancellationError) else { return nil }
            if links.contains(where: { $0.url == box.url }) { problem = PeelError.noted(error, couldNot: String(localized: "open \(box.title)", table: "Shared")) }
            return nil
        }
    }

    /// A deliverable from a box's Jamie in a tribe (docs/jamie-tribes.md,
    /// "From a box"): strut's UI on the box its post named showing it
    /// alone, as that box's member, the token checked first as Open checks
    /// it (`page(of:)`). Nil at once for a box not linked here at that
    /// address (`AgentArtifact.Handle.link(in:)`), which is never sent the
    /// token; else nil with why in `problem` (or `notice`), as Open.
    public func page(showing handle: AgentArtifact.Handle, title: String) async -> OrgPageRequest? {
        guard let box = handle.link(in: links) else { return nil }
        return await page(of: box)?.showing(handle.shown, title: title)
    }

    // MARK: - A server's Jamie from the agent

    /// The servers that go on the Mac's strut as peers (`BoxLink.peers`):
    /// what the agent's `＠` offers and asks.
    public var peers: [BoxLink] {
        BoxLink.peers(of: links, allowsLoopback: profile?.kind == .development)
    }

    /// A deliverable from `server`'s Jamie in the agent's DM, its handle
    /// naming the server by its id on the Mac's strut (`/peers/peel/…`,
    /// `@peel/<app>`): on the server's own strut UI as its member, that hop
    /// taken off (`AgentArtifact.Handle.onOrg`), the token checked first as
    /// Open checks it (`page(of:)`). Nil for a handle naming another, or with
    /// why in `problem` (or `notice`), as Open.
    public func page(on server: BoxLink, showing handle: AgentArtifact.Handle, title: String) async -> OrgPageRequest? {
        guard handle.peer == server.peerID, let shown = handle.onOrg else { return nil }
        return await page(of: server)?.showing(shown, title: title)
    }

    /// The app `name` alone on `box`'s own strut UI, as its member
    /// (`?app=<name>&solo=1`), named `title`, for Apps (docs/box-apps.md):
    /// the token checked first as Open checks it (`home(of:)`). With
    /// `version`, that version rather than the live one (`?app=<name>@vN`,
    /// strut's specs/API.md §14.3), which strut opens to its members alone;
    /// the page then says it is a preview of it, everyone else opening
    /// `live`. Throws why it does not open, in words; `CancellationError`
    /// when Peel closed or let the box go meanwhile, whose token is then not
    /// handed on.
    public func page(of box: BoxLink, app name: String, title: String, version: String? = nil, live: String? = nil) async throws -> OrgPageRequest {
        guard AgentArtifact.Handle.isAppName(name), version.map(AppVersions.isLabel) ?? true else {
            throw PeelError(String(localized: "That app's name can't be opened.", table: "Shared"))
        }
        let generation = generation
        let home = try await home(of: box)
        guard generation == self.generation, links.contains(where: { $0.url == box.url }) else { throw CancellationError() }
        // `name@vN`: checked above as a name and a version, each.
        guard var page = home.showing(.app(version.map { "\(name)@\($0)" } ?? name), title: title) else {
            throw PeelError(String(localized: "\(box.title)'s address can't be read.", table: "Shared"))
        }
        if let version { page.preview = OrgPageRequest.Preview(shown: version, live: live) }
        return page
    }

    /// The linked box and app link that `url` targets, when `url` is one of
    /// this account's linked boxes' strut UI pages carrying `?app=<name>`
    /// (with optional `&version=` and `&input=`). Nil for any other URL.
    public func appLink(for url: URL) -> (box: BoxLink, link: StrutAppLink)? {
        for box in links {
            if let link = box.appLink(from: url) {
                return (box, link)
            }
        }
        return nil
    }

    /// Opens `link`'s app on `box`'s own strut UI, as its member, forwarding
    /// `link.input`, with the token checked first (`page(of:)`). Nil with why
    /// in `problem` (or `notice`), or when Peel closed or unlinked the box.
    public func page(of box: BoxLink, link: StrutAppLink, title: String? = nil) async -> OrgPageRequest? {
        guard let home = await page(of: box), var page = home.showing(link) else { return nil }
        page.title = title
            ?? apps[box.url]?.first(where: { $0.name == link.app.app?.name })?.title
            ?? link.app.app?.name
        return page
    }

    /// Whether `page` is a box's this account is linked to: it stays open
    /// while the box does.
    public func shows(_ page: OrgPageRequest) -> Bool {
        links.contains { $0.home.peer == page.peer }
    }

    // MARK: - Jamie in tribes

    /// Reads every box's places (`BoxClient.places`, docs/jamie-tribes.md,
    /// "From a box"), each unless read in the last `age` seconds; one read
    /// per box at a time, joined, the boxes side by side. A read that fails
    /// keeps what was read before and says why (`placesProblems`).
    public func readPlaces(ifOlderThan age: TimeInterval = 0) async {
        let reads = links.map { readPlaces(of: $0, ifOlderThan: age) }
        for read in reads { await read.value }
    }

    private func readPlaces(of box: BoxLink, ifOlderThan age: TimeInterval) -> Task<Void, Never> {
        if places[box.url] != nil, let at = placesReadAt[box.url], Date().timeIntervalSince(at) < age { return Task {} }
        if let reading = placesReading[box.url] { return reading }
        let generation = generation
        let changes = placesChanges[box.url]
        let reading = Task {
            defer { if generation == self.generation { placesReading[box.url] = nil } }
            do {
                let read = try await asMember(box) { try await BoxClient(box: $0.url).places($0) }
                // Closed, or the box forgotten, meanwhile: nothing of it is kept.
                guard generation == self.generation, links.contains(where: { $0.url == box.url }) else { return }
                placesProblems[box.url] = nil
                // Added or removed here while it was asked: older than what is kept, so the next read asks again.
                guard changes == placesChanges[box.url] else { return }
                places[box.url] = read
                placesReadAt[box.url] = Date()
            } catch {
                guard generation == self.generation, links.contains(where: { $0.url == box.url }), !(error is CancellationError) else { return }
                placesProblems[box.url] = PeelError.noted(error, couldNot: String(localized: "read which tribes have Jamie on \(box.title)", table: "Shared"))
            }
        }
        placesReading[box.url] = reading
        return reading
    }

    /// Adds `tribe` on `box` (`BoxClient.addPlace`): the box's Jamie joins
    /// it and answers `@jamie` there, as this person. Answers that Jamie's
    /// key. A throw is the box's refusal in words, and changes nothing.
    public func addJamie(to tribe: Tribe, from box: BoxLink) async throws -> String {
        guard let link = tribe.link else {
            throw PeelError(String(localized: "This tribe's server isn't known here, so Jamie can't join it.", table: "Shared"))
        }
        let generation = generation
        let jamie = try await asMember(box) {
            try await BoxClient(box: $0.url).addPlace($0, tribe: tribe.pubkey, link: link, name: tribe.name)
        }
        guard generation == self.generation, links.contains(where: { $0.url == box.url }) else { return jamie }
        var said = places[box.url] ?? BoxPlaces(jamie: jamie, tribes: [])
        said.jamie = jamie
        said.tribes.insert(tribe.pubkey.lowercased())
        places[box.url] = said
        added[box.url, default: [:]][tribe.pubkey.lowercased()] = jamie
        placesChanges[box.url, default: 0] += 1
        placesProblems[box.url] = nil
        return jamie
    }

    /// Removes `tribe` (its key) from this person's places on `box`: its
    /// Jamie leaves. Answers that Jamie's key when the tribe was theirs
    /// there: the member whose mark goes with it. A throw changes nothing.
    @discardableResult
    public func removeJamie(from tribe: String, on box: BoxLink) async throws -> String? {
        let key = tribe.lowercased()
        let jamie = places[box.url].flatMap { $0.tribes.contains(key) ? $0.jamie : nil }
        let generation = generation
        try await asMember(box) { try await BoxClient(box: $0.url).removePlace($0, tribe: key) }
        guard generation == self.generation else { return nil }
        places[box.url]?.tribes.remove(key)
        added[box.url]?[key] = nil
        placesChanges[box.url, default: 0] += 1
        placesProblems[box.url] = nil
        return jamie
    }

    /// The Jamie keys of the boxes `tribe` was added on from this device
    /// this session, while it is still there. A box's own list is its
    /// database, and one Peel is merely linked to could name any tribe and
    /// any key in it: so a box's Jamie is approved unasked only where the
    /// person just added it here, and its request otherwise waits in
    /// Members (docs/jamie-tribes.md, "From a box").
    public func jamiesAdded(in tribe: String) -> [String] {
        let key = tribe.lowercased()
        return links.compactMap { box in
            guard places[box.url]?.tribes.contains(key) != false else { return nil }
            return added[box.url]?[key]
        }
    }

    /// What `box`'s places, calls and apps said, and their reads, let go; every box's with nil.
    private func forgetReads(of box: URL?) {
        let gone = box.map { [$0] } ?? Array(Set(places.keys).union(placesProblems.keys).union(placesReading.keys).union(added.keys)
            .union(calls.keys).union(callsReading.keys).union(apps.keys).union(appsReading.keys).union(unreadApps)
            .union(photoSyncing.keys).union(notifying.keys).union(notifyTasks.keys).union(notified.keys))
        for box in gone {
            photoSyncing[box]?.cancel()
            photoSyncing[box] = nil
            notifying[box] = nil
            notifyTasks[box] = nil
            notified[box] = nil
            appsReading[box]?.cancel()
            apps[box] = nil
            appsReading[box] = nil
            unreadApps.removeAll { $0 == box }
            placesReading[box]?.cancel()
            places[box] = nil
            placesProblems[box] = nil
            placesReadAt[box] = nil
            placesReading[box] = nil
            placesChanges[box] = nil
            added[box] = nil
            callsReading[box]?.cancel()
            calls[box] = nil
            callsReadAt[box] = nil
            callsReading[box] = nil
        }
    }

    // MARK: - Apps

    /// Every linked box's apps, in the order the boxes were linked.
    public var listedApps: [WorkspaceApp] { links.flatMap { apps[$0.url] ?? [] } }

    /// The app `name` that `box` lists, while it is linked.
    public func app(on box: URL, name: String) -> WorkspaceApp? {
        guard links.contains(where: { $0.url == box }) else { return nil }
        return apps[box]?.first { $0.name == name }
    }

    /// The package `name` as `box` keeps it now (`BoxClient.package`), read
    /// as its member; nil when it keeps none.
    public func package(_ name: String, on box: BoxLink) async throws -> Data? {
        try await asMember(box) { try await BoxClient(box: $0.url).package(name, $0) }
    }

    /// Reads every box's apps as its member (`BoxClient.apps`), the boxes
    /// side by side, one read per box at a time (joined). One that does not
    /// answer keeps what it listed (`unreadApps`); one that refuses (403,
    /// 404) lists none; one let go takes its apps with it. The reads, for a
    /// caller that waits (a pull to refresh).
    @discardableResult
    public func readApps() -> Task<Void, Never> {
        let reads = links.map { readApps(of: $0) }
        return Task { for read in reads { await read.value } }
    }

    @discardableResult
    private func readApps(of box: BoxLink) -> Task<Void, Never> {
        if let reading = appsReading[box.url] { return reading }
        let generation = generation
        var reading: Task<Void, Never>?
        reading = Task {
            // Only this read's slot: one begun after a Forget and a new link keeps its own.
            defer { if generation == self.generation, appsReading[box.url] == reading { appsReading[box.url] = nil } }
            let read: Result<[WorkspaceApp], AppsReadFailure>
            do {
                read = .success(try await asMember(box) { try await BoxClient(box: $0.url).apps($0) })
            } catch is CancellationError {
                return
            } catch {
                Diagnostics.note(error: error)
                read = .failure(AppsReadFailure(error))
            }
            // Closed, or the box forgotten or let go, meanwhile: nothing of it is kept.
            guard generation == self.generation, links.contains(where: { $0.url == box.url }) else { return }
            switch read {
            case .success(let listed):
                if apps[box.url] != listed { apps[box.url] = listed }
            case .failure(let failure) where failure.lostAccess:
                if apps[box.url] != [] { apps[box.url] = [] }
            case .failure:
                if !unreadApps.contains(box.url) { unreadApps.append(box.url) }
                return
            }
            unreadApps.removeAll { $0 == box.url }
        }
        appsReading[box.url] = reading
        return reading ?? Task {}
    }

    // MARK: - Jamie in calls

    /// Reads what every box says of its calls (`BoxClient.groupCalls`),
    /// each unless read in the last `age` seconds; one read per box at a
    /// time, the boxes side by side. A read that fails keeps what was read
    /// before: a box down at that moment is said when a call asks it in.
    public func readCalls(ifOlderThan age: TimeInterval = 0) async {
        let reads = links.map { readCalls(of: $0, ifOlderThan: age) }
        for read in reads { await read.value }
    }

    private func readCalls(of box: BoxLink, ifOlderThan age: TimeInterval) -> Task<Void, Never> {
        if calls[box.url] != nil, let at = callsReadAt[box.url], Date().timeIntervalSince(at) < age { return Task {} }
        if let reading = callsReading[box.url] { return reading }
        let generation = generation
        let reading = Task {
            defer { if generation == self.generation { callsReading[box.url] = nil } }
            do {
                let read = try await asMember(box) { try await BoxClient(box: $0.url).groupCalls($0) }
                guard generation == self.generation, links.contains(where: { $0.url == box.url }) else { return }
                // Written only when it changed: every row and menu reading `calls` is drawn again.
                if calls[box.url] != read { calls[box.url] = read }
                callsReadAt[box.url] = Date()
            } catch {
                guard generation == self.generation, !(error is CancellationError) else { return }
                Diagnostics.note(error: error)
            }
        }
        callsReading[box.url] = reading
        return reading
    }

    /// Asks `box`'s Jamie into `link`'s call (`BoxClient.startGroupCall`),
    /// as this person, its starter; with `record`, recording on the canvas
    /// unless the box says it can't (`BoxCalls.records`).
    /// The box is asked again first whether it can join a call on
    /// `callServer` (`BoxCalls.joins`), unless it said so in the last
    /// minute. Throws why not, in words; nothing is posted then.
    public func startCall(on box: BoxLink, link: CallLink, record: Bool, callServer: String) async throws {
        await readCalls(of: box, ifOlderThan: 60).value
        // Never read: asked once more, so why it can't be read is what is said.
        if calls[box.url] == nil {
            let read = try await asMember(box) { try await BoxClient(box: $0.url).groupCalls($0) }
            if links.contains(where: { $0.url == box.url }) { calls[box.url] = read }
        }
        guard calls[box.url]?.joins(callServer: callServer) == true else {
            throw PeelError(calls[box.url]?.group == true
                ? String(localized: "Jamie from \(box.title) joins calls on another call server.", table: "Shared")
                : String(localized: "Jamie from \(box.title) can't join calls yet.", table: "Shared"))
        }
        let record = record && calls[box.url]?.records != false
        let generation = generation
        let jamie = try await asMember(box) { try await BoxClient(box: $0.url).startGroupCall($0, link: link, record: record) }
        if generation == self.generation { inCall[CallKey(link)] = (box.url, jamie) }
    }

    /// Whether `box`'s Jamie may be asked to record on the canvas, as it
    /// last said (`BoxCalls.records`); true until it says.
    public func records(on box: BoxLink) -> Bool {
        calls[box.url]?.records != false
    }

    // MARK: - Proposals

    /// The box linked here at exactly `box` (`BoxLink.url`, as
    /// `Seller.base` reads it); nil for any other address.
    public func link(at box: URL) -> BoxLink? {
        links.first { $0.url == box }
    }

    /// `call` on strut's proposals on the box linked at `box`, as its member
    /// with the token kept now (`asMember`: one the box no longer takes
    /// renewed once), sent to the kept link's own address, never another
    /// (docs/box-proposals.md). Throws, unasked, for an address not linked here.
    public func proposals<T: Sendable>(on box: URL, _ call: @Sendable (StrutProposalClient) async throws -> T) async throws -> T {
        guard let link = link(at: box) else {
            throw PeelError(String(localized: "Peel is no longer linked to \(BoxLink.title(of: box)).", table: "Shared"))
        }
        return try await asMember(link) { try await call(try BoxClient(box: $0.url).proposals($0)) }
    }

    // MARK: - Talk

    /// `box`'s Talk home (docs/box-talk.md), when it last said its Jamie
    /// takes calls (`BoxCalls.talk`); nil for one not read yet, so no row
    /// shows and then goes. Named as the call menu names it, so two boxes
    /// with one name stay apart (`JamieChoices.name(of:)`).
    public func talkHome(of box: BoxLink) -> TalkHome? {
        guard calls[box.url]?.talk == true else { return nil }
        return TalkHome(box: box, name: JamieChoices(boxes: links).name(of: box))
    }

    /// The boxes whose Jamie takes Talk calls, in the order they were linked.
    public var talkHomes: [TalkHome] {
        links.compactMap(talkHome(of:))
    }

    /// A Talk call with the Jamie of the box `home` is (`BoxClient.talk`),
    /// as its member with the token kept now (`asMember`: one the box no
    /// longer takes renewed once). A box no longer linked here is never
    /// asked; throws why not in words.
    public func talk(_ home: TalkHome, voice: TalkVoice?) async throws -> TalkTicket {
        let unlinked = PeelError(String(localized: "Peel is no longer linked to \(home.name).", table: "Shared"))
        guard home.isBox, let box = link(at: home.url) else { throw unlinked }
        let generation = generation
        let ticket = try await asMember(box) { try await BoxClient(box: $0.url).talk($0, voice: voice) }
        // Forgotten, or the account closed, while it was asked: no room is joined.
        guard generation == self.generation, links.contains(where: { $0.url == home.url }) else { throw unlinked }
        return ticket
    }

    // MARK: - Jamie's screen

    /// The screen `participant` (their LiveKit identity) shares in `link`'s
    /// call as the live app (stadeum plans/call-canvas.md §6.5): the app its
    /// `screen` link names (`CallChatWire.jamieScreen`, `BoxApp`), when they
    /// are the Jamie of the box this device knows is in that call
    /// (`inCall`), as the box's member, the token checked first
    /// (`home(of:)`). Nil for any other address, box or participant (anyone
    /// on a call can take Jamie's name and attributes), a call whose box did
    /// not say who its Jamie is, a box that does not take the token, or one
    /// closed meanwhile: the call keeps the video then.
    public func screen(_ url: URL, in link: CallLink, from participant: String) async -> OrgPageRequest? {
        guard let app = jamiesApp(url, in: link, from: participant), let box = self.link(at: app.box) else { return nil }
        let generation = generation
        guard let home = try? await home(of: box), generation == self.generation else { return nil }
        return home.showing(app.link)
    }

    /// `url` as an app on the box whose Jamie `participant` (their LiveKit
    /// identity) is in `link`'s call, as this device knows it (`inCall`):
    /// nil for any other address, box or participant, since anyone on a call
    /// can take Jamie's name and attributes. What `screen` opens.
    public func jamiesApp(_ url: URL, in link: CallLink, from participant: String) -> BoxApp? {
        guard let app = BoxApp(url, on: links.map(\.url)), let known = inCall[CallKey(link)],
              known.box == app.box, known.jamie == participant else { return nil }
        return app
    }

    /// The person's own ticket into `link`'s encrypted call, under `name`,
    /// from the box whose Jamie is in it (`BoxClient.callTicket`; the box is
    /// told the room alone, never the key):
    /// each box that may be in a call on `callServer` is asked at once (one
    /// not read yet, or that joins calls there: no other box is told the
    /// room), and the first ticket is taken. Nil when none is in it, or none
    /// answers in `wait`: the join goes through the call server then, without
    /// waiting on a slow box. A box's failure is noted, never said: the call
    /// is joined all the same.
    public func callTicket(for link: CallLink, name: String, callServer: String?, wait: Duration = .seconds(8)) async -> BoxCallTicket? {
        let room = link.room
        let asked = links.filter { calls[$0.url].map { $0.joins(callServer: callServer) } ?? true }
        guard !asked.isEmpty else { return nil }
        let generation = generation
        let race = TicketRace(boxes: asked.count)
        // A join given up ends the race at once.
        let answer = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.waiting = continuation
                for box in asked {
                    Task {
                        do {
                            let ticket = try await asMember(box) { try await BoxClient(box: $0.url).callTicket($0, room: room, name: name) }
                            race.answer(ticket.map { ($0, box.url) })
                        } catch {
                            Diagnostics.note(error: error)
                            race.answer(nil)
                        }
                    }
                }
                race.timer = Task {
                    try? await Task.sleep(for: wait)
                    if !Task.isCancelled { race.end() }
                }
            }
        } onCancel: {
            Task { @MainActor in race.end() }
        }
        guard generation == self.generation, let (ticket, box) = answer else { return nil }
        inCall[CallKey(link)] = (box, ticket.agent)
        return ticket
    }

    // MARK: - Renewing

    /// Renews each box when due, looking every hour while the account is open,
    /// and catches up any pending profile picture syncs.
    private func keepRenewed() {
        renewing?.cancel()
        let generation = generation
        renewing = Task {
            while !Task.isCancelled, generation == self.generation {
                await renewDue()
                if generation == self.generation { await syncPhotosIfNeeded().value }
                if generation == self.generation { await registerPhone().value }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Renews every box that is due (`BoxLink.due`). A failure is said and
    /// tried again within the hour: the token lasts a week, and the key,
    /// which renews it, lasts.
    func renewDue(at now: Date = Date()) async {
        let generation = generation
        for box in links where box.due(at: now) {
            do {
                try await renew(box, at: now)
            } catch {
                guard generation == self.generation else { return }
                // Forgotten meanwhile: the others are still renewed.
                if error is CancellationError { continue }
                problem = PeelError.noted(error, couldNot: String(localized: "renew Peel's link to \(box.title)", table: "Shared"))
            }
        }
    }

    /// A new token for `box`, kept; nil when the box no longer links the
    /// key (`403 not_linked`): it is let go and `notice` says so. Throws
    /// `CancellationError` when the account closed or the box was forgotten meanwhile.
    @discardableResult
    func renew(_ box: BoxLink, at now: Date = Date()) async throws -> BoxLink? {
        guard let sign else { throw PeelError(String(localized: "Peel's account is not open.", table: "Shared")) }
        let generation = generation
        let renewal = try await BoxClient(box: box.url).renew(box, now: now, sign: sign)
        guard generation == self.generation, links.contains(where: { $0.url == box.url }) else { throw CancellationError() }
        switch renewal {
        case .renewed(var renewed):
            // Switches changed while it was asked stay as they are now.
            if let current = link(at: box.url) {
                renewed.syncPhoto = current.syncPhoto
                renewed.syncedPhotoURL = current.syncedPhotoURL
                renewed.phone = current.phone
            }
            try keep(renewed)
            return renewed
        case .unlinked:
            drop(box)
            return nil
        }
    }

    /// `renew`, joined while one for the box is under way, and none when the
    /// box's token kept is no longer `box`'s (renewed meanwhile): calls that
    /// meet a refused token at once sign once.
    private func renewOnce(_ box: BoxLink) async throws -> BoxLink? {
        if let current = link(at: box.url), current.token != box.token { return current }
        if let renewal = renewals[box.url] { return try await renewal.value }
        let renewal = Task { try await renew(box) }
        renewals[box.url] = renewal
        defer { if renewals[box.url] == renewal { renewals[box.url] = nil } }
        return try await renewal.value
    }

    /// Keeps `link` (the Keychain first), in place of the box's earlier one.
    private func keep(_ link: BoxLink, notifyPeers: Bool = true) throws {
        guard let profile, !unreadable else { return }
        var kept = links
        if let at = kept.firstIndex(where: { $0.url == link.url }) { kept[at] = link } else { kept.append(link) }
        try BoxLink.write(kept, to: profile.boxes)
        links = kept
        problem = nil
        if notifyPeers { linksChanged?() }
    }

    /// Lets `box` go: its member removed the link there.
    private func drop(_ box: BoxLink) {
        guard let profile else { return }
        let kept = links.filter { $0.url != box.url }
        try? BoxLink.write(kept, to: profile.boxes)
        links = kept
        forgetReads(of: box.url)
        notice = Self.unlinked(box)
        linksChanged?()
    }

    /// What is said of a box that no longer links the key.
    static func unlinked(_ box: BoxLink) -> String {
        String(localized: "\(box.title) removed Peel's link, so Peel let it go. Link it again from Connect there.", table: "Shared")
    }
}

extension AppModel {
    /// Whether `page` is on a box still linked: a page open on anything else,
    /// and its token, go.
    public func stillShows(_ page: OrgPageRequest) -> Bool {
        boxes.shows(page)
    }
}

extension BoxLink {
    /// The box's own strut UI as its member (`OrgPageRequest`): its token as
    /// the first request's bearer and in the page's storage, never in an
    /// address. strut's UI lists the box's apps and opens them in place.
    public var home: OrgPageRequest {
        let base = url.absoluteString.hasSuffix("/") ? url.absoluteString : url.absoluteString + "/"
        let folder = URL(string: base) ?? url
        return OrgPageRequest(url: folder, token: token, peer: peer, workspace: title, title: title)
    }

    /// The app link `url` names on this box's strut UI (`?app=<name>` with
    /// optional `&version=` and `&input=`), when `url` targets this box's
    /// strut UI (exact origin match, or its `strut.<host>` / bare `<host>`
    /// counterpart on the same scheme and port). Nil for any other host,
    /// path, or query (a run, a job, a file, or another server's public app).
    public func appLink(from url: URL) -> StrutAppLink? {
        let home = home
        guard let folder = Self.matchedFolder(for: url, homeURL: home.url, homeFolder: home.folder) else { return nil }
        return StrutAppLink(url, folder: folder, from: .org)
    }

    /// Returns the Strut UI folder to match `url` against when `url` has the
    /// same scheme and port as `homeURL` and either the exact same host or its
    /// `strut.` subdomain counterpart (`strut.peel.stadeum.ai` <-> `peel.stadeum.ai`).
    /// When `url` uses the `strut.` subdomain of a mounted bare host, Strut's UI
    /// lives at `"/"` on the `strut.` host.
    private static func matchedFolder(for url: URL, homeURL: URL, homeFolder: String) -> String? {
        if OrgPageRequest.origin(of: url) == OrgPageRequest.origin(of: homeURL) { return homeFolder }
        guard let urlScheme = url.scheme?.lowercased(),
              let homeScheme = homeURL.scheme?.lowercased(),
              urlScheme == homeScheme,
              let urlHost = url.host()?.lowercased(),
              let homeHost = homeURL.host()?.lowercased() else { return nil }
        let urlPort = url.port.flatMap { ($0 == 443 && urlScheme == "https") || ($0 == 80 && urlScheme == "http") ? nil : $0 }
        let homePort = homeURL.port.flatMap { ($0 == 443 && homeScheme == "https") || ($0 == 80 && homeScheme == "http") ? nil : $0 }
        guard urlPort == homePort else { return nil }
        if urlHost == "strut.\(homeHost)" { return "/" }
        if homeHost == "strut.\(urlHost)" { return homeFolder }
        return nil
    }
}

/// A box's link in words, the same on the Mac and the iPhone.
public enum BoxWords {
    /// The question: "Do you want to link your Peel account to \"<host>\"?".
    public static func title(_ offer: BoxLinkOffer) -> String {
        String(localized: "Do you want to link your Peel account to \"\(offer.host)\"?", table: "Shared")
    }

    /// When to say yes: a link someone else sent would link Peel to them.
    public static var caution: String { String(localized: "Link only if you just asked for this.", table: "Shared") }

    /// Where a box is linked from, for the rows.
    public static var howToLink: String { String(localized: "To link Peel to a Stadeum server, choose Link Peel in Connect in its Jamie app.", table: "Shared") }

    /// The toggle label for syncing the account's profile picture to a box.
    public static var syncPhotoLabel: String { String(localized: "Sync profile picture", table: "Shared") }

    /// The toggle for a box's notifications on this phone.
    public static var notifyLabel: String { String(localized: "Notifications", table: "Shared") }
}

/// A call as `Boxes.inCall` keeps it: its room and key, since the same
/// room with another key, or none, is another call (`CallStore.join`).
private struct CallKey: Hashable {
    let room: String
    let key: String?

    init(_ link: CallLink) {
        room = link.room
        key = link.encryptionKey
    }
}

/// The boxes asked for a ticket at once (`Boxes.callTicket`): the first
/// ticket ends it, as does the last box saying it has none, or the wait.
@MainActor
private final class TicketRace {
    /// The ticket, and the box that gave it.
    typealias Answer = (ticket: BoxCallTicket, box: URL)
    var waiting: CheckedContinuation<Answer?, Never>?
    /// The wait, stopped once the race ends.
    var timer: Task<Void, Never>?
    private var unanswered: Int

    init(boxes: Int) {
        unanswered = boxes
    }

    func answer(_ ticket: Answer?) {
        unanswered -= 1
        if ticket != nil || unanswered == 0 { end(ticket) }
    }

    func end(_ ticket: Answer? = nil) {
        waiting?.resume(returning: ticket)
        waiting = nil
        timer?.cancel()
    }
}

extension AppModel {
    /// The linked servers the Mac puts on its strut as peers
    /// (`BoxLink.peers`, docs/box-agent-peer.md): what the agent's `＠` offers
    /// and asks.
    public var serverPeers: [BoxLink] { boxes.peers }

    /// The linked server a deliverable from the agent's DM is on: the one
    /// its handle's first hop names; nil for one that names none.
    public func server(of handle: AgentArtifact.Handle) -> BoxLink? {
        guard let peer = handle.peer else { return nil }
        return serverPeers.first { $0.peerID == peer }
    }
}
