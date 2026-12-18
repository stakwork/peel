import Foundation
import PeelCore
import PeelDiagnostics

extension CallPresence {
    /// Someone is on it.
    public var isLive: Bool { !(people ?? []).isEmpty }
}

/// Calls: who is on the ones being watched, the recent calls across chats
/// and in the open chat, and the call this device is on, with joining,
/// starting and leaving. `AppModel` holds one (`calls`), attaches it with
/// the account and says when the app locks and what the open chat shows.
@MainActor @Observable
public final class CallStore {
    /// The call server links are checked against (`Engine.callServer`);
    /// nil when the account has none, and then no message is a call.
    public private(set) var server: String?
    /// Who is on each call being watched, by room: the recent calls across
    /// chats (`watches`), and those a card or the header shows.
    public internal(set) var presence: [String: CallPresence] = [:] {
        didSet { refreshLiveCounts() }
    }
    /// The views and model watches on each room and the chat each shows it
    /// in; not observed, so a card scrolling in or out redraws nothing.
    @ObservationIgnored private var watchers: [String: [UUID: String]] = [:]
    /// The messages that may be recent calls, across chats, from storage.
    @ObservationIgnored private var recentMessages: [Message] = []
    /// The store's own watch of each `WatchedCall`, by chat and room,
    /// whatever chat is open, and the wake-up for the next change.
    @ObservationIgnored private var watches: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var watchExpiry: Task<Void, Never>?
    /// The open chat's newest calls under 12 hours, at most three, newest
    /// first: what the header watches. Set with the rows, when it changes.
    public private(set) var recent: [CallLink] = []
    /// The call this device is on, and its window.
    public internal(set) var call: (any OngoingCall)?
    /// A join held back because another device of this account is already
    /// on the call, until the person says what to do: "Switch to this
    /// device" or "Stay on both devices", or Cancel. Nothing is connected
    /// (and no call of this device's left) until they choose.
    public private(set) var choosingDevice: PendingJoin?
    /// The person's answer for the join held in `choosingDevice`.
    @ObservationIgnored private var deviceChoice: CheckedContinuation<DeviceChoice, Never>?
    /// Looks up who is on a call before it is joined (`otherDevice`), nil for
    /// the engine's presence feed; a test sets it.
    @ObservationIgnored var peopleOnCall: ((_ link: CallLink) async -> [CallParticipant]?)?
    /// The goodbye of the calls left, which a quit waits for.
    @ObservationIgnored public private(set) var leaving: Task<Void, Never>?
    /// How long "The call moved to your other device." stays in its chat.
    static let movedNoticeDuration: Duration = .seconds(5)
    static var movedNotice: String { String(localized: "The call moved to your other device.", table: "Shared") }
    /// The chat showing that notice and the timer that takes it down;
    /// a new handoff restarts the timer.
    @ObservationIgnored private var movedChat: String?
    @ObservationIgnored private var movedTimer: Task<Void, Never>?
    /// How many are on each chat's watched calls (the busiest), for chats
    /// with someone on one: the sidebar's green phone, with the call you
    /// are on (`liveCount(in:)`). Kept apart so a presence tick that
    /// changes no count redraws no row.
    public private(set) var liveCounts: [String: Int] = [:]
    /// Why the last join of a room failed, shown beside its Join.
    public private(set) var failures: [String: String] = [:]
    /// The room being joined and the chat a call is being started in, for
    /// the spinner inside the button clicked.
    public private(set) var joiningRoom: String?
    public private(set) var startingIn: String?
    /// Whether the recent calls across chats are watched: while the app is
    /// unlocked. Locked, no call is watched.
    @ObservationIgnored var watchesRecent = false {
        didSet { if watchesRecent != oldValue { refreshWatches() } }
    }
    /// The notices shown inside chats (`AppModel.conversationNotices`),
    /// changed by a join or start from the header, whose card may be out
    /// of sight: the chat, and what its notice becomes from what it was.
    @ObservationIgnored var chatNotice: (_ chat: String, _ change: (String?) -> String?) -> Void = { _, _ in }
    /// A chat's title for the call window ("#tribe" or the contact's name),
    /// looked up when a call is joined, so a rejoin shows a rename.
    @ObservationIgnored var chatTitle: (_ chat: String) -> String = { _ in String(localized: "Call", table: "Shared") }
    /// Asks a box's Jamie into a call about to be posted, with the call's
    /// key, recording on the canvas or not (`Boxes.startCall`). Throws why
    /// it would not come.
    @ObservationIgnored var boxCall: (_ box: BoxLink, _ link: CallLink, _ record: Bool) async throws -> Void = { box, _, _ in
        throw PeelError(String(localized: "Peel is no longer linked to \(box.title).", table: "Shared"))
    }
    /// Where a join of an encrypted call asks the boxes this device is
    /// linked to for the person's own ticket (`Boxes.callTicket`), so what
    /// they ask the box's Jamie runs as them. Nil: through the call server.
    @ObservationIgnored var boxTicket: Engine.BoxTicketSource?
    /// Why no call can be joined or started now, in words: a Talk call is on
    /// (`TalkStore.isOn`). Nil when one can.
    @ObservationIgnored var busy: () -> String? = { nil }
    /// The start-call pulldown's options for each chat, keyed by `chat`
    /// (`Engine.callStartSettings`, this device's): the Jamie a call brings
    /// (`jamie`: a box's `JamieSource.id`, "" for No Jamie, nil before any
    /// was chosen in that chat, when a tribe's "Answers from" decides),
    /// whether it records on the canvas, and whether screen sharing includes
    /// Peel's windows. Kept per chat as they are changed and as a call starts,
    /// so the next call in that chat starts the way the last one did
    /// (`AppModel.callJamie(in:)`).
    public private(set) var startSettings: [String: CallStartSettings] = [:]
    /// The latest write of `startSettings` (`save`).
    @ObservationIgnored private var saving: Task<Void, Never>?

    /// The start-call options kept for `chat`, or the defaults if none yet.
    public func startSettings(in chat: String) -> CallStartSettings {
        startSettings[chat] ?? CallStartSettings()
    }

    /// Whether calls in `chat` with a box's Jamie record on the canvas:
    /// everything said then reaches the box's model (call-canvas.md §7).
    public func recordsOnCanvas(in chat: String) -> Bool {
        startSettings(in: chat).recordOnCanvas
    }

    /// Whether screen sharing in `chat` includes Peel's own windows.
    public func includePeelWindows(in chat: String) -> Bool {
        startSettings(in: chat).includePeelWindows
    }

    /// A join waiting for the person's choice about their other device.
    public struct PendingJoin {
        public let link: CallLink
        public let chat: String
        public let title: String
        let ticket: CallTicket
        let camera: Bool
    }

    enum DeviceChoice { case switchHere, stay, cancel }

    /// How long a join waits to hear who is on the call before it goes
    /// ahead without knowing.
    static let presenceWait: Duration = .milliseconds(2500)

    @ObservationIgnored private let provider: any CallProvider
    @ObservationIgnored private var engine: Engine?

    public init(provider: any CallProvider) {
        self.provider = provider
    }

    // MARK: Account

    /// The account's engine and call server, once it opens, and the
    /// start-call options kept per chat.
    func attach(_ engine: Engine, server: String?, startSettings: [String: CallStartSettings] = [:]) {
        self.engine = engine
        self.server = server
        self.startSettings = startSettings
    }

    /// The account is gone: no watch, no failure, and the call is left.
    func reset() {
        engine = nil
        server = nil
        startSettings = [:]
        saving = nil
        presence = [:]
        watchers = [:]
        recentMessages = []
        refreshWatches()
        failures = [:]
        joiningRoom = nil
        startingIn = nil
        answerDeviceChoice(.cancel)
        leave()
    }

    // MARK: Presence

    public func presence(of room: String) -> CallPresence {
        presence[room] ?? .unknown
    }

    /// Whether you are on the call in `room`, or joining it.
    public func isOnCall(_ room: String) -> Bool {
        call?.link.room == room && call?.isOn == true
    }

    /// How many are on a call in `chat` now, for its sidebar row: its
    /// busiest watched call, or the one you are on there.
    public func liveCount(in chat: String) -> Int {
        let yours = call.flatMap { $0.chat == chat && $0.isOn ? $0.people.count : nil } ?? 0
        return max(liveCounts[chat] ?? 0, yours)
    }

    private func refreshLiveCounts() {
        var counts: [String: Int] = [:]
        for (room, presence) in presence {
            guard presence.isLive, let count = presence.people?.count else { continue }
            for chat in Set(watchers[room, default: [:]].values) { counts[chat] = max(counts[chat] ?? 0, count) }
        }
        if counts != liveCounts { liveCounts = counts }
    }

    /// Who is on `link`'s call, kept in `presence` until the task watching
    /// is cancelled (a card scrolled away, the chat closed, a watch of the
    /// store's stopped by `refreshWatches`). The engine shares one
    /// subscription per room between watchers.
    public func watch(_ link: CallLink, in chat: String) async {
        guard let engine else { return }
        let room = link.room, id = UUID()
        watchers[room, default: [:]][id] = chat
        // A room already known lights its new chat at once.
        refreshLiveCounts()
        defer {
            watchers[room]?[id] = nil
            if watchers[room]?.isEmpty != false {
                watchers[room] = nil
                // Its didSet works the counts out again.
                presence[room] = nil
            } else {
                refreshLiveCounts()
            }
        }
        guard let stream = try? await engine.callPresence(of: link) else { return }
        for await presence in stream where !Task.isCancelled && self.presence[room] != presence {
            self.presence[room] = presence
        }
    }

    // MARK: Recent calls

    /// Follows the messages that may be recent calls, in every chat;
    /// throws when storage cannot read them.
    func observeRecent(_ storage: Storage) async throws {
        for try await messages in storage.recentCallMessages() where !Task.isCancelled {
            recentMessages = messages
            refreshWatches()
        }
    }

    /// Watches the newest recent call in each chat (`WatchedCall.watched`,
    /// at most eight) while the app is unlocked, whatever chat is open, so
    /// the sidebar knows and a card shows its count at once. A watch stops
    /// when its call ages out (a wake-up at the soonest), its chat is left
    /// or deleted (it drops out of storage's list), on lock and on an
    /// account change (`reset`). The call server reconnects a dropped feed
    /// with backoff.
    private func refreshWatches() {
        let messages = watchesRecent ? recentMessages : []
        let calls = WatchedCall.watched(in: messages, server: server)
        // One watch per call and chat: the same link posted in two chats lights both.
        let wanted = Dictionary(calls.map { ("\($0.chat) \($0.link.room)", $0) }, uniquingKeysWith: { first, _ in first })
        for (key, task) in watches where wanted[key] == nil {
            task.cancel()
            watches[key] = nil
        }
        for (key, watched) in wanted where watches[key] == nil {
            watches[key] = Task {
                await self.watch(watched.link, in: watched.chat)
                // Ended on its own (no engine, a refusal, the feed closed):
                // the next refresh starts it again, never in a loop.
                if !Task.isCancelled { self.watches[key] = nil }
            }
        }
        watchExpiry?.cancel()
        watchExpiry = WatchedCall.nextChange(of: calls, in: messages).map { next in
            Task {
                try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSinceNow)))
                if !Task.isCancelled { refreshWatches() }
            }
        }
    }

    /// The open chat's recent calls, from its rows.
    func refreshRecent(from rows: [ChatRow]) {
        let now = Date.now
        // A row's date is its newest message's, never older than its call.
        // Presence is asked only for calls that may be live (`CallLink.mayBeLive`).
        // A plain loop, run on every change of the rows: a chain of lazy
        // collections here costs a busy chat milliseconds per message.
        // One per room, the link with a key winning: an encrypted call
        // posted again without its key is never joined in the clear from here.
        var calls: [CallLink] = []
        for row in rows.reversed() {
            guard calls.count < 3, now.timeIntervalSince(row.date) < CallLink.liveAge else { break }
            guard let call = row.call, CallLink.mayBeLive(row.message, now: now) else { continue }
            if let at = calls.firstIndex(where: { $0.room == call.room }) {
                if calls[at].encryptionKey == nil, call.encryptionKey != nil { calls[at] = call }
            } else {
                calls.append(call)
            }
        }
        if calls != recent { recent = calls }
    }

    // MARK: The call you are on

    /// Runs a join or a start, then brings the call window up if there is
    /// a call to show (joining one you are on just opens it). The view
    /// passes the window opening in.
    public func openingWindow(_ open: @escaping @MainActor () -> Void, after action: @escaping @MainActor () async -> Bool) {
        Task { if await action() { open() } }
    }

    /// The chat of the call you are on, when it is not `room`'s: joining
    /// or starting another asks in place first ("Leave the call in #design
    /// and join?"), never leaving it silently.
    public func otherCall(than room: String?) -> String? {
        guard let call, call.isOn, call.link.room != room else { return nil }
        return call.title
    }

    /// Joins a call: a ticket from the call server, then the call window's
    /// room, titled with the chat, with the microphone on and the camera off
    /// unless `camera`. Returns whether there is a call to show; on failure
    /// the reason shows beside the card's Join, or as the chat's notice for
    /// a join or start from the header (`failureInChat`), whose card may be
    /// out of sight. The call you were on (its leaving already confirmed)
    /// goes only once the ticket has come, so a failed join leaves you on it.
    public func join(_ link: CallLink, in chat: String, camera: Bool = false, failureInChat: Bool = false) async -> Bool {
        // The same room with another key (or none) is another call: joined in its place.
        if isOnCall(link.room), call?.link.encryptionKey == link.encryptionKey { return true }
        if let reason = provider.unavailable ?? busy() {
            Diagnostics.note(errorKind: .call)
            if failureInChat { chatNotice(chat) { _ in reason } } else { failures[link.room] = reason }
            return false
        }
        guard joiningRoom == nil, let engine else { return false }
        joiningRoom = link.room
        defer { joiningRoom = nil }
        failures[link.room] = nil
        // Only a failure of its own: the chat may be showing another notice.
        if failureInChat {
            chatNotice(chat) { $0?.hasPrefix("Could not join the call") == true ? nil : $0 }
        }
        do {
            let ticket = try await engine.callTicket(for: link, in: chat, box: boxTicket)
            guard self.engine === engine else { return false }
            return try await join(with: ticket, link: link, chat: chat, camera: camera, engine: engine)
        } catch {
            if failureInChat {
                let notice = PeelError.noted(error, couldNot: String(localized: "join the call", table: "Shared"))
                chatNotice(chat) { _ in notice }
            } else {
                failures[link.room] = PeelError.noted(error)
            }
            return false
        }
    }

    /// The join once its ticket is in hand: asks first when another device
    /// of this account is already on the call (before anything connects),
    /// then leaves the call this device is on and joins. Cancel connects
    /// nothing and touches no call.
    func join(with ticket: CallTicket, link: CallLink, chat: String, camera: Bool, engine: Engine) async throws -> Bool {
        var stay = false
        let title = chatTitle(chat)
        if await otherDevice(on: link, ticket: ticket, engine: engine) {
            switch await askAboutOtherDevice(PendingJoin(link: link, chat: chat, title: title, ticket: ticket, camera: camera)) {
            case .cancel: return false
            case .stay: stay = true
            case .switchHere: break
            }
            guard self.engine === engine else { return false }
        }
        leave()
        let joined = try provider.join(
            ticket, link: link, chat: chat, title: title, camera: camera, stay: stay, includePeelWindows: includePeelWindows(in: chat)
        )
        joined.movedAway = { [weak self, weak joined] in if let joined { self?.movedAway(joined) } }
        (joined as? any SystemEndingCall)?.onSystemEnd = { [weak self, weak joined] in
            if let joined, self?.call === joined { self?.leave() }
        }
        call = joined
        return true
    }

    /// Whether another device of this account looks to be on the call: a
    /// participant with another identity, this side's name and not Jamie
    /// (both devices join under the same name), in a snapshot of the
    /// presence feed taken in at most `presenceWait`. Unknown, failed or
    /// late is no: a join is never held up by it. Only decides whether to
    /// ask; leaving on a handoff rests on `CallHandoff`'s MAC.
    private func otherDevice(on link: CallLink, ticket: CallTicket, engine: Engine) async -> Bool {
        let people: [CallParticipant]?
        if let peopleOnCall {
            people = await peopleOnCall(link)
        } else {
            people = await Self.snapshot(of: link, engine: engine)
        }
        // This device's own call on the room, dropped and joined again, may
        // still be listed under its old identity.
        let mine = call?.link.room == link.room ? call?.identity : nil
        return (people ?? []).contains {
            $0.identity != ticket.identity && $0.identity != mine && !$0.isJamie && $0.nickname == ticket.participantName
        }
    }

    /// The first word of the presence feed that says who is on, or nil if
    /// it says nothing in `presenceWait`.
    private static func snapshot(of link: CallLink, engine: Engine) async -> [CallParticipant]? {
        let wait = presenceWait
        return await withTaskGroup(of: [CallParticipant]?.self) { group in
            group.addTask {
                guard let stream = try? await engine.callPresence(of: link) else { return nil }
                for await presence in stream {
                    switch presence {
                    case .live(let people): return people
                    case .ended: return []
                    case .unknown: continue
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: wait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Holds the join while the person chooses.
    private func askAboutOtherDevice(_ pending: PendingJoin) async -> DeviceChoice {
        // One prompt at a time (`joiningRoom` keeps a second join out): a
        // stray earlier one is cancelled rather than left hanging.
        answerDeviceChoice(.cancel)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancel)
                    return
                }
                deviceChoice = continuation
                choosingDevice = pending
            }
        } onCancel: {
            Task { @MainActor in self.answerDeviceChoice(.cancel) }
        }
    }

    private func answerDeviceChoice(_ choice: DeviceChoice) {
        choosingDevice = nil
        let waiting = deviceChoice
        deviceChoice = nil
        waiting?.resume(returning: choice)
    }

    /// Calls in `chat` bring Jamie from `source` (a box), or none (`.noJamie`).
    public func pickJamie(_ source: JamieSource, in chat: String) {
        save(in: chat) { $0.jamie = source.id }
    }

    /// Whether calls in `chat` with a box's Jamie record on the canvas.
    public func setRecordsOnCanvas(_ on: Bool, in chat: String) {
        save(in: chat) { $0.recordOnCanvas = on }
    }

    /// Whether screen sharing in `chat` includes Peel's own windows.
    public func setIncludePeelWindows(_ on: Bool, in chat: String) {
        save(in: chat) { $0.includePeelWindows = on }
    }

    /// Changes the start-call options for `chat` and keeps them with the
    /// account. Writes go in order, each after the one before, so the last
    /// change is the one kept.
    private func save(in chat: String, _ change: (inout CallStartSettings) -> Void) {
        var entry = startSettings[chat] ?? CallStartSettings()
        change(&entry)
        guard entry != startSettings[chat] else { return }
        var all = startSettings
        all[chat] = entry
        keep(all)
    }

    /// Drops the start-call options kept for `chat`: a tribe this account
    /// left or deleted (`AppModel.leave`, `AppModel.deleteTribe`), so the
    /// map holds only chats still here.
    public func forgetStartSettings(in chat: String) {
        guard startSettings[chat] != nil else { return }
        var all = startSettings
        all[chat] = nil
        keep(all)
    }

    /// Takes `all` as the start-call options and writes them with the
    /// account, each write after the one before, so the last is the one kept.
    private func keep(_ all: [String: CallStartSettings]) {
        startSettings = all
        guard let engine else { return }
        let before = saving
        saving = Task {
            await before?.value
            try? await engine.setCallStartSettings(all)
        }
    }

    /// Starts a call in `chat` (the call message, free in a DM and 3 sats
    /// in a tribe) and joins it, with your camera on for a video call.
    /// With Jamie from a box, the call is encrypted: a new room and key,
    /// the box's Jamie asked in with them (recording on the canvas if
    /// `recordsOnCanvas(in: chat)`), and only then the link posted with its key
    /// (docs/jamie-calls.md, "From a box"). Nothing is posted if Jamie
    /// cannot come, never a call without Jamie in its place. Nothing is
    /// sent while a join or another start runs.
    public func start(in chat: String, audioOnly: Bool, jamie: CallJamie? = nil) async -> Bool {
        // Nothing posted (a call message costs 3 sats in a tribe) for a
        // call this device could not join.
        if let reason = provider.unavailable ?? busy() {
            Diagnostics.note(errorKind: .call)
            chatNotice(chat) { _ in reason }
            return false
        }
        guard startingIn == nil, joiningRoom == nil, let engine else { return false }
        startingIn = chat
        defer { startingIn = nil }
        do {
            let record = recordsOnCanvas(in: chat)
            let link: CallLink
            switch jamie {
            case .box(let box):
                let call = try await engine.newCall(in: chat, audioOnly: audioOnly, encrypted: true)
                try await boxCall(box, call, record)
                guard self.engine === engine else { return false }
                // A Talk call begun while the box was asked: nothing posted.
                // The box's Jamie leaves a room no one joins within a minute.
                if let reason = busy() { throw PeelError(reason) }
                _ = try await engine.postCall(call, in: chat)
                link = call
            case nil:
                link = try await engine.startCall(in: chat, audioOnly: audioOnly).link
            }
            // The next call in `chat` starts as this one did: its Jamie
            // (No Jamie included) and the options as they are.
            save(in: chat) { $0.jamie = jamie?.source.id ?? JamieSource.noJamie.id }
            await saving?.value
            return await join(link, in: chat, camera: !audioOnly, failureInChat: true)
        } catch {
            let notice = PeelError.noted(error, couldNot: String(localized: "start the call", table: "Shared"))
            chatNotice(chat) { _ in notice }
            return false
        }
    }

    /// Leaves the call you are on; its window closes. The room says
    /// goodbye in the background (`leaving`).
    public func leave() {
        guard let call else { return }
        self.call = nil
        let earlier = leaving
        leaving = Task {
            await earlier?.value
            await call.leave()
        }
    }

    /// Another device on this account joined the call: it keeps it, and
    /// this one leaves, saying so in the chat.
    func movedAway(_ moved: any OngoingCall) {
        guard call === moved else { return }
        leave()
        let chat = moved.chat
        clearMovedNotice()
        chatNotice(chat) { _ in Self.movedNotice }
        movedChat = chat
        movedTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.movedNoticeDuration)
            if !Task.isCancelled { self?.clearMovedNotice() }
        }
    }

    /// Takes the handoff notice down (timer, dismissal or leaving its
    /// chat), leaving any other notice the chat has since shown.
    func clearMovedNotice() {
        movedTimer?.cancel()
        movedTimer = nil
        guard let chat = movedChat else { return }
        movedChat = nil
        chatNotice(chat) { $0 == Self.movedNotice ? nil : $0 }
    }

    /// A chat's notice was dismissed by hand: stop the timer if it was ours.
    func noticeDismissed(in chat: String) {
        if movedChat == chat { clearMovedNotice() }
    }

    /// The open chat changed: the handoff notice does not follow.
    func chatChanged(to chat: String?) {
        if movedChat != nil, movedChat != chat { clearMovedNotice() }
    }

    /// "Switch to this device": the join goes on, and the other device leaves.
    public func switchToThisDevice() { answerDeviceChoice(.switchHere) }

    /// "Stay on both devices": both keep the call.
    public func stayOnBothDevices() { answerDeviceChoice(.stay) }

    /// Dismissed without choosing: nothing is joined, no call is touched.
    public func cancelDeviceChoice() { answerDeviceChoice(.cancel) }

    /// Leaves, and waits until every room left has said goodbye: when Peel quits.
    public func end() async {
        leave()
        await leaving?.value
    }

    /// A call whose connection was lost, joined again with a new ticket.
    public func rejoin() {
        guard let call, !call.isOn else { return }
        Task { _ = await join(call.link, in: call.chat, camera: call.wantsCamera) }
    }
}

/// Where a call started in a chat brings Jamie from: one of the boxes Peel is
/// linked to (its own Jamie, asked into Peel's encrypted room).
public enum CallJamie: Equatable, Identifiable, Sendable {
    case box(BoxLink)

    /// What `CallStore.startSettings` keeps for it.
    public var source: JamieSource {
        switch self {
        case .box(let box): JamieSource(box)
        }
    }

    public var id: String { source.id }
}
