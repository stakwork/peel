import Foundation
import Observation
import PeelCore
import UserNotifications

/// Local notifications for messages that arrive while Peel runs, and the Dock
/// badge. Remote push is separate and off: the phone's app delegate collects
/// the APNs token and its notification extension is built, but registering
/// the token with the account's server is behind `PeelPushFlags.registerWithHub`
/// (default off), because the server keeps one push token per account and
/// it belongs to the official app until the hub routes by app ID for Peel
/// (docs/phases/07-iphone.md, "Push: what is built"). This type keeps
/// working as it does and posts nothing on the phone.
///
/// What notifies is PeelCore's `NotificationPolicy`: messages and payment
/// requests from others past the chat's read marker, a request to join a
/// tribe this account owns, a call someone started (as "Started a call"
/// under who started it), all by the chat's mute level; someone adding this
/// account as a contact (`contactAdded`); sats received, one notification
/// per arrival however many payments it holds (`moneyReceived`). Nothing
/// from the first history of a session or a restore, nothing where the
/// policy says the chat is quiet, and more than a few at once from one chat
/// (a catch-up after sleep) become one summary.
@MainActor @Observable
public final class Notifier {
    public enum Permission: Sendable { case unavailable, notAsked, denied, allowed }

    public private(set) var permission: Permission = .unavailable
    /// Whether a notification may say what a message says; kept with the account.
    public var showsText = true
    /// Whether a notification shows a banner, plays a sound, both or neither; kept on this device.
    public var style = NotificationPolicy.Style.default
    /// The chosen sound's name; "" is the default.
    public var sound = ""
    /// "Not now" on the offer, for this Mac.
    public private(set) var offerDismissed = UserDefaults.standard.bool(forKey: Notifier.offerDismissedKey)

    /// The chats, read states and lock state that decide what to show.
    @ObservationIgnored public weak var model: AppModel?
    /// The badge on Peel's icon and the system's notification settings.
    @ObservationIgnored private let presence: any AppPresence

    /// Nil when running outside an app bundle, where the notification
    /// center is not available, and offscreen, which posts nothing.
    @ObservationIgnored private let center: UNUserNotificationCenter?
    @ObservationIgnored private let delegate: Delegate?
    @ObservationIgnored private var storage: Storage?
    /// True until the first history run of the session ends: what it brings
    /// is what the sidebar already counts on opening.
    @ObservationIgnored private var firstSync = true
    @ObservationIgnored private var pending: [Message] = []
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    /// Guards against a message delivered twice in one session.
    @ObservationIgnored private var posted: Set<String> = []
    /// Guards against a server alert delivered twice for the same `(origin, id, seq)`.
    @ObservationIgnored private var postedServerAlerts: Set<String> = []
    @ObservationIgnored private var badge = 0
    /// Chats that may have notifications in Notification Center.
    @ObservationIgnored private var chatsShown: Set<String> = []

    private static let offerDismissedKey = "notificationOfferDismissed"
    private static let category = "message"
    public static let serverAlertCategory = "server_alert"
    public static let serverAlertWantedAction = "server_alert_wanted"
    public static let serverAlertNoisyAction = "server_alert_noisy"
    /// More than this many from one chat at once become one summary.
    private static let summaryAbove = 3
    /// Messages arriving this close together are shown together.
    private static let gathering: Duration = .milliseconds(400)
    private static let hiddenText = String(localized: "New message", table: "Shared")
    public static let hiddenServerAlertText = String(localized: "New server alert", table: "Shared")
    /// The thread of money notifications; a click opens Payments.
    public static let paymentsThread = "payments"
    /// The thread an automation's result was notified under before strut
    /// was the agent; a click on one still in Notification Center opens the agent chat.
    public static let agentThread = "agent"

    public init(presence: any AppPresence) {
        self.presence = presence
        guard presence.postsNotifications else {
            center = nil
            delegate = nil
            return
        }
        let center = UNUserNotificationCenter.current()
        self.center = center
        let delegate = Delegate()
        self.delegate = delegate
        center.delegate = delegate
        // When the system hides previews (the lock screen, by default), only
        // this shows: no sender, no text.
        let wantedAction = UNNotificationAction(
            identifier: Self.serverAlertWantedAction,
            title: String(localized: "Always alert", table: "Shared"),
            options: []
        )
        let noisyAction = UNNotificationAction(
            identifier: Self.serverAlertNoisyAction,
            title: String(localized: "Show less like this", table: "Shared"),
            options: []
        )
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: Self.category, actions: [], intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: Self.hiddenText, options: []
            ),
            UNNotificationCategory(
                identifier: Self.serverAlertCategory,
                actions: [wantedAction, noisyAction],
                intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: Self.hiddenServerAlertText,
                options: []
            ),
        ])
        delegate.open = { [weak self] chat, message in self?.model?.openFromNotification(chat, messageID: message) }
        delegate.serverAlertAction = { [weak self] origin, id, interaction in
            self?.model?.handleServerAlertNotification(origin: origin, id: id, interaction: interaction)
        }
    }

    /// Whether to offer turning notifications on: never asked, not declined here.
    public var offersPermission: Bool { permission == .notAsked && !offerDismissed }

    // MARK: Permission

    public func refreshPermission() async {
        guard let center else { return }
        let current: Permission = switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .notAsked
        case .denied: .denied
        default: .allowed
        }
        if current != permission { permission = current }
    }

    /// Shows the system's question; the answer can be changed only in System Settings.
    public func requestPermission() async {
        _ = try? await center?.requestAuthorization(options: [.alert, .sound, .badge])
        await refreshPermission()
    }

    public func dismissOffer() {
        offerDismissed = true
        UserDefaults.standard.set(true, forKey: Self.offerDismissedKey)
    }

    // MARK: Account

    public func attach(_ storage: Storage, showsText: Bool) {
        clearSession()
        self.storage = storage
        self.showsText = showsText
        center?.getDeliveredNotifications { [weak self] notifications in
            let chats = Set(notifications.map(\.request.content.threadIdentifier))
            Task { @MainActor in self?.chatsShown.formUnion(chats) }
        }
    }

    /// The account is gone from this Mac: nothing of it stays on screen.
    public func reset() {
        clearSession()
        setBadge(0)
        removeAllDelivered()
    }

    private func clearSession() {
        storage = nil
        flushTask?.cancel()
        flushTask = nil
        firstSync = true
        pending = []
        posted = []
        postedServerAlerts = []
    }

    /// Nothing an earlier notification said stays readable, for when Peel locks.
    public func removeAllDelivered() {
        chatsShown = []
        center?.removeAllDeliveredNotifications()
    }

    // MARK: Messages

    public func received(_ message: Message, _ arrival: Engine.Arrival) {
        guard center != nil, permission == .allowed else { return }
        switch arrival {
        case .live: break
        case .history: guard !firstSync else { return }
        case .restore: return
        }
        guard NotificationPolicy.kind(of: message, callServer: model?.calls.server) != nil else { return }
        pending.append(message)
        if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: Self.gathering)
                guard !Task.isCancelled else { return }
                self?.flush()
            }
        }
    }

    public func historyEnded() {
        firstSync = false
    }

    private func flush() {
        flushTask = nil
        let batch = pending.filter { $0.uuid.map { posted.insert($0).inserted } ?? false }
        pending = []
        guard let center, let model, storage != nil else { return }
        let (policy, locked) = policy(model)
        for (chat, messages) in Dictionary(grouping: batch, by: \.chat) {
            let owns = model.tribes[chat]?.isOwner == true
            let shown = messages.filter {
                policy.notifies($0, ownsTribe: owns, callServer: model.calls.server) != nil
            }
            guard !shown.isEmpty else { continue }
            // A call always shows on its own; more than a few others become one summary.
            let others = shown.filter { $0.type != MessageType.call }
            var single = shown
            if others.count > Self.summaryAbove {
                single = shown.filter { $0.type == MessageType.call }
                let (name, place) = names(chat, sender: others.last?.senderAlias)
                post(center, id: "summary-\(chat)", chat: chat, message: others.first?.id, locked: locked,
                     title: place ?? name, subtitle: nil, body: Formatting.count(others.count, .newMessage))
            }
            for message in single {
                let member = Sender(member: message)
                let (name, place) = names(chat, sender: member.alias)
                post(center, id: message.uuid ?? UUID().uuidString, chat: chat, message: message.id, locked: locked,
                     title: place == nil ? name : member.name,
                     subtitle: place, body: body(of: message))
            }
            chatsShown.insert(chat)
        }
    }

    // MARK: Contacts

    /// Someone added this account (`Engine.Event.contactAdded`): the core
    /// accepted them already, so this is news, not a request. Not held to the
    /// read marker (answering them moves the server's past their key exchange
    /// at once); quiet for their chat open in front of you, and when muted.
    public func contactAdded(_ message: Message) {
        guard let center, permission == .allowed, let model, storage != nil,
              message.uuid.map({ posted.insert($0).inserted }) ?? true else { return }
        let (policy, locked) = policy(model)
        guard !policy.isQuiet(message.chat) else { return }
        let (name, _) = names(message.chat, sender: message.senderAlias)
        post(center, id: "contact-\(message.uuid ?? UUID().uuidString)", chat: message.chat, message: nil,
             locked: locked, title: name, subtitle: nil, body: String(localized: "Added you as a contact", table: "Shared"), hidden: String(localized: "New contact", table: "Shared"))
        chatsShown.insert(message.chat)
    }

    // MARK: Money

    /// Sats received, gathered into one arrival: one notification for all of
    /// it. A payment or boost in a chat follows that chat's level (only
    /// "all" lets it through: it mentions nobody) and stays quiet for the chat
    /// open in front of you; a paid invoice (a request in a chat too) always
    /// shows. Nothing while Payments is open in front of you.
    public func moneyReceived(_ receipts: [Receipt]) {
        guard let center, permission == .allowed, let model, storage != nil else { return }
        let (policy, locked) = policy(model)
        if !locked, model.isFrontmost, model.destination == .payments { return }
        let shown = receipts.filter { receipt in
            guard let chat = receipt.chat, receipt.kind != .invoice else { return true }
            return !policy.isQuiet(chat)
        }
        guard let first = shown.first else { return }
        var seen: Set<String> = []
        let sources = shown.map(source).filter { seen.insert($0).inserted }
        let body = shown.count == 1 ? describe(first, from: sources[0])
            : String(localized: "From \(ListFormatter.localizedString(byJoining: sources))", table: "Shared")
        post(center, id: "money-\(first.paymentHash ?? UUID().uuidString)", chat: Self.paymentsThread, message: nil, locked: locked,
             title: Receipt.label(shown), subtitle: nil, body: body, hidden: String(localized: "Sats received", table: "Shared"))
        chatsShown.insert(Self.paymentsThread)
    }

    // MARK: Stadeum Server Alerts

    /// Delivers an evaluated Stadeum server alert according to the wave-one
    /// `ServerAlertDeliveryDecision` (`silent | badge | banner | sound |
    /// lockscreen | urgent | voice`).
    public func deliverServerAlert(_ event: ServerEvent, decision: ServerAlertDeliveryDecision) {
        let dedupeKey = "\(event.origin)#\(event.id)#\(event.seq)"
        guard postedServerAlerts.insert(dedupeKey).inserted else { return }

        switch decision.channel {
        case .silent:
            return
        case .badge:
            setBadge(badge + 1)
            return
        case .banner, .lockscreen, .sound, .urgent, .voice:
            break
        }

        if decision.speaksAloud, !decision.spokenText.isEmpty {
            presence.speakAlert(decision.spokenText)
        }

        if decision.postsNotification, let center, permission == .allowed {
            let content = UNMutableNotificationContent()
            content.title = decision.notificationTitle
            content.body = decision.notificationBody
            if decision.playsSound {
                content.sound = decision.soundName.isEmpty
                    ? .default
                    : UNNotificationSound(named: UNNotificationSoundName(decision.soundName))
            }
            content.interruptionLevel = decision.isTimeSensitive ? .timeSensitive : .active
            let host = ServerAlertPreferenceItem.serverIdentifier(for: event.origin)
            content.threadIdentifier = "server-alert:\(host)"
            content.categoryIdentifier = Self.serverAlertCategory
            content.userInfo = [
                "serverAlertOrigin": event.origin,
                "serverAlertID": event.id,
            ]
            center.add(UNNotificationRequest(
                identifier: "server-alert-\(event.storageKey)",
                content: content,
                trigger: nil
            ))
        } else if decision.playsSound, !decision.speaksAloud {
            presence.playSound(named: decision.soundName)
        }
    }

    /// What decides, from what is on screen now, and whether Peel is locked
    /// (or due to lock), when a notification names nobody.
    private func policy(_ model: AppModel) -> (policy: NotificationPolicy, locked: Bool) {
        let locked = model.phase != .ready || model.isLockDue
        let inView = model.isFrontmost && !locked ? model.selectedChat : nil
        return (NotificationPolicy(chatInView: inView, readStates: model.readStates), locked)
    }

    /// A chat's name (a contact's, or the sender's when nothing is stored)
    /// and, for a tribe, "#name" as the place.
    private func names(_ chat: String, sender: String?) -> (name: String, place: String?) {
        let conversation = model?.conversations.first { $0.chat == chat }
        let name = conversation?.name ?? sender ?? Sender.unnamed
        return (name, conversation?.isTribe == true ? "#\(name)" : nil)
    }

    /// Who it came from: the contact, the tribe member and tribe, or an
    /// invoice (a request's chat names who paid it).
    private func source(_ receipt: Receipt) -> String {
        guard let chat = receipt.chat else { return String(localized: "an invoice", table: "Shared") }
        let (name, place) = names(chat, sender: receipt.member?.alias)
        guard let place else { return name }
        return "\(receipt.member?.name ?? Sender.unnamed) in \(place)"
    }

    private func describe(_ receipt: Receipt, from source: String) -> String {
        let note = self.note(receipt.note)
        switch receipt.kind {
        case .payment: return String(localized: "From \(source)\(note)", table: "Shared")
        case .boost: return String(localized: "Boost from \(source)", table: "Shared")
        case .invoice: return receipt.chat == nil ? String(localized: "Invoice paid\(note)", table: "Shared") : String(localized: "\(source) paid your request\(note)", table: "Shared")
        }
    }

    /// ": " and a payment's note or a request's memo, when notifications show text.
    private func note(_ text: String?) -> String {
        guard showsText, let text = text?.nilIfEmpty else { return "" }
        return ": \(text.prefix(200))"
    }

    private func body(of message: Message) -> String {
        if message.type == MessageType.memberRequest {
            return String(localized: "\(Sender(member: message).name) wants to join", table: "Shared")
        }
        // The title names who, the subtitle the tribe.
        if message.type == MessageType.call { return String(localized: "Started a call", table: "Shared") }
        if message.type == MessageType.invoice {
            guard let msat = message.amountMsat, msat > 0 else { return String(localized: "Payment request\(note(message.preview))", table: "Shared") }
            return String(localized: "Requested \(Sats.format(msat: msat))\(note(message.preview))", table: "Shared")
        }
        // Text, or for an attachment what it is ("Image", "File: notes.pdf").
        guard showsText, let preview = message.preview.nilIfEmpty else { return Self.hiddenText }
        return String(preview.prefix(400))
    }

    /// While Peel is locked a notification names nobody and says nothing.
    private func post(
        _ center: UNUserNotificationCenter, id: String, chat: String, message: Int64?, locked: Bool,
        title: String, subtitle: String?, body: String, hidden: String = hiddenText
    ) {
        let delivery = NotificationPolicy.delivery(style: style, sound: sound)
        let content = UNMutableNotificationContent()
        switch delivery {
        case .silent:
            return
        case .soundOnly(let name):
            presence.playSound(named: name)
            return
        case .banner(let name):
            content.sound = name.map { $0.isEmpty ? .default : UNNotificationSound(named: UNNotificationSoundName($0)) }
        }
        content.title = locked ? "Peel" : title
        if let subtitle, !locked { content.subtitle = subtitle }
        content.body = locked ? hidden : body
        content.threadIdentifier = chat
        content.categoryIdentifier = Self.category
        var info: [String: Any] = ["chat": chat]
        info["message"] = message
        content.userInfo = info
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    // MARK: Read state

    /// Keeps the Dock badge equal to what the sidebar counts, and takes away
    /// the notifications of chats whose read marker moved, here or elsewhere.
    /// On the iPhone only while Peel is in front: away, the pushes set it.
    public func readStatesChanged(to states: [String: ChatReadState], from previous: [String: ChatReadState], unread: Int) {
        if !presence.badgeFollowsPushWhileAway || presence.isFrontmost { setBadge(unread) }
        let read = chatsShown.filter { chat in
            guard let before = previous[chat], let after = states[chat]?.lastRead else { return false }
            return after > before.lastRead ?? -1
        }
        removeDelivered(in: read)
    }

    /// Peel is leaving the front (the iPhone): the icon shows what it
    /// counts until the next push. Written even when it matches the last
    /// count, which a push may have changed since.
    public func leftForeground(unread: Int) {
        guard presence.badgeFollowsPushWhileAway else { return }
        setBadge(unread, always: true)
    }

    private func setBadge(_ count: Int, always: Bool = false) {
        guard always || count != badge else { return }
        badge = count
        presence.showBadge(count)
    }

    /// Takes away these chats' notifications, read or open in front of you.
    public func removeDelivered(in chats: Set<String>) {
        let chats = chats.intersection(chatsShown)
        guard let center, !chats.isEmpty else { return }
        chatsShown.subtract(chats)
        // One that arrives while this runs is about a newer message: keep it.
        let now = Date.now
        center.getDeliveredNotifications { notifications in
            let ids = notifications
                .filter { chats.contains($0.request.content.threadIdentifier) && $0.date <= now }
                .map(\.request.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }
}

/// Receives clicks on notifications, which the system delivers off the main thread.
private final class Delegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    /// Set once, on the main actor, before any notification is posted.
    @MainActor var open: ((String, Int64?) -> Void)?
    @MainActor var serverAlertAction: ((String, String, ServerEventInteraction) -> Void)?

    /// Shown even while Peel is in front: only chats other than the open one get here.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        if let origin = info["serverAlertOrigin"] as? String,
           let eventID = info["serverAlertID"] as? String {
            let interaction: ServerEventInteraction? = switch response.actionIdentifier {
            case UNNotificationDefaultActionIdentifier: .opened
            case Notifier.serverAlertWantedAction: .wanted
            case Notifier.serverAlertNoisyAction: .noisy
            default: nil
            }
            if let interaction {
                await MainActor.run { serverAlertAction?(origin, eventID, interaction) }
            }
            return
        }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let chat = info["chat"] as? String else { return }
        let message = info["message"] as? Int64
        await MainActor.run { open?(chat, message) }
    }
}
