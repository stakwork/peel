import Foundation
import PeelCore
import PeelPush
import PeelUI
import UIKit
import UserNotifications
import os

/// The app delegate SwiftUI's `@UIApplicationDelegateAdaptor` needs for the
/// APNs callbacks, which `App` has no way to receive.
final class PeelAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Set before launch finishes, so the tap that launched a killed app is
        // delivered here (it is held in `PendingNavigation` until the account is open).
        UNUserNotificationCenter.current().delegate = self
        // A token needs no permission, so it is asked for at every launch
        // (Apple advises it: the token can change).
        application.registerForRemoteNotifications()
        // The permission question is not asked here: with no account yet it
        // waits for the account to open (`PushCoordinator.requestLaunchPermission`).
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushCoordinator.shared.received(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PushCoordinator.shared.failed(error)
    }

    /// A tap on a push: the route is kept, not opened, since the app may be
    /// launching, locked or still onboarding; `PushCoordinator.openPending`
    /// opens it when an account is open. Foreground presentation is left to
    /// the system's default (unchanged).
    ///
    /// The completion-handler form, not `async`: the system calls this on the
    /// main thread and UIKit requires the handler there, while a nonisolated
    /// `async` one has Swift call it from a background thread when the
    /// function returns, which UIKit traps on ("Call must be made on main
    /// thread") as the app opens from the tap.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            PendingNavigation.shared.submit(
                userInfo: response.notification.request.content.userInfo, id: response.notification.request.identifier)
        }
        completionHandler()
    }

    /// A push received (silent, `content-available`): either a minimal Stadeum
    /// alert wake (`stadeum.alert.wake`) triggering an immediate cursor-deduplicated
    /// pull, or a Sphinx chat push connecting and fetching in the background window.
    /// The handler is called once, on the main thread.
    func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let wake = AlertPushWake(userInfo: userInfo)
        Task { @MainActor in
            let fetched = await PushCoordinator.shared.fetchOnReceive(alertWake: wake)
            completionHandler(fetched ? .newData : .noData)
        }
    }

    /// Portrait, except on the chat (see `OrientationLock`).
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}

/// Remote push on the phone (docs/phases/07-iphone.md, "Push: what is
/// built"): holds the APNs token, makes the push key in the Keychain group
/// the notification extension shares, and, only when
/// `PeelPushFlags.registerWithHub` is on, registers the token with the
/// account's server. Never logs the token or the key.
@MainActor
final class PushCoordinator {
    static let shared = PushCoordinator()

    private static let log = Logger(subsystem: "com.sphinx.peel", category: "push")
    private let config = PushConfig.current
    private var token: String?
    private weak var model: AppModel?
    /// The model for a fetch on receipt, held weakly from launch; `model`
    /// above is only set while an account is open.
    private weak var fetchModel: AppModel?
    private var registered: String?
    /// Tracks the last `(token, box URLs)` registered with Stadeum alert push-wake
    /// so we avoid redundant `stadeum/alerts/register-push` calls.
    private var registeredStadeumKey: String?
    /// The names map being written; the next write waits for it, so the last
    /// one started is the last one kept.
    private var namesTask: Task<Void, Never>?

    private var launchPermissionAsked = false

    /// So a test push can be shown. Debug builds only; it touches neither the
    /// hub flag nor any registration. Asked at most once per launch: at
    /// launch when an account exists (locked, or open), otherwise when the
    /// account first opens after onboarding (a new account or a restore).
    func requestLaunchPermission() {
        #if DEBUG
        guard !launchPermissionAsked else { return }
        launchPermissionAsked = true
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) }
        #endif
    }

    func use(_ model: AppModel) {
        fetchModel = model
    }

    /// A push arrived: if `alertWake` is a Stadeum `stadeum.alert.wake` signal,
    /// triggers an immediate cursor-deduplicated pull on that Stadeum box; otherwise
    /// runs a bounded Sphinx chat connect and fetch (`AppModel.fetchInBackground`).
    /// Runs inside a background task ended exactly once, and cancelled if the
    /// system is about to suspend the app.
    func fetchOnReceive(alertWake: AlertPushWake? = nil) async -> Bool {
        guard let model = fetchModel ?? model else { return false }
        var taskID = UIBackgroundTaskIdentifier.invalid
        let work = Task { () -> Bool in
            if let alertWake {
                return await model.alerts.handlePushWake(
                    alertWake,
                    links: model.boxes.links,
                    notifier: model.notifier
                )
            }
            return await model.fetchInBackground()
        }
        let began = Date()
        taskID = UIApplication.shared.beginBackgroundTask(withName: alertWake != nil ? "peel.alerts.wake" : "peel.push.fetch") {
            Diagnostics.recordPushFetch(.expired, elapsed: Date().timeIntervalSince(began))
            work.cancel()
        }
        Diagnostics.recordPushFetch(.begin, secondsLeft: UIApplication.shared.backgroundTimeRemaining)
        let fetched = await work.value
        Diagnostics.recordPushFetch(.end, elapsed: Date().timeIntervalSince(began))
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
        return fetched
    }

    /// An account is open: ask permission (only if pushes can come), and
    /// register if the token is already here.
    func accountOpened(_ model: AppModel) {
        self.model = model
        model.boxes.phone = { [weak self] in try await self?.phone(turningOn: $0) }
        model.boxes.registerPhone()
        requestLaunchPermission()
        if PeelPushFlags.registerWithHub() {
            // The system asks once; later calls return the answer.
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) }
        }
        Task { await registerIfReady() }
        refreshNames()
    }

    /// The account's server is reached. A registration tried while it was
    /// still connecting sent nothing, so it is tried again; one already
    /// registered is not sent twice.
    func connected() {
        Task { await registerIfReady() }
    }

    private var opening = false

    /// Opens the tapped push's chat if one waits and an account is open;
    /// otherwise it stays pending (locked, onboarding, still loading). The
    /// route is taken once, so a second call finds nothing. A chat the
    /// account does not have is dropped quietly; one whose chats have not
    /// loaded yet is kept pending, not dropped.
    func openPending(model: AppModel, router: PhoneRouter) {
        guard !opening, model.phase == .ready, let engine = model.engine, PendingNavigation.shared.hasPending else { return }
        guard let route = PendingNavigation.shared.take() else { return }
        opening = true
        Task {
            defer { opening = false }
            // Chats load just after the account opens; a cold start can be slow.
            for _ in 0..<33 where model.conversations.isEmpty && model.phase == .ready {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard model.phase == .ready else { PendingNavigation.shared.submit(route); return }
            // Still no chats: they have not loaded, so keep the route for the next try.
            guard !model.conversations.isEmpty else { PendingNavigation.shared.submit(route); return }
            let chat: String?
            switch route {
            case .chat(let id): chat = id
            case .child(let kind, let index):
                let contacts = (try? await engine.contacts()) ?? []
                chat = contacts.first { $0.childIndex == index }.map(\.pubkey).flatMap { key in
                    model.conversations.first { $0.chat == key && $0.isTribe == (kind == .tribe) }?.chat
                }
            }
            guard model.phase == .ready else { PendingNavigation.shared.submit(route); return }
            guard let chat, model.conversations.contains(where: { $0.chat == chat }) else { return }
            router.openChat(chat)
        }
    }

    /// Takes away the delivered pushes of chats that are read, or open in
    /// front of you (`DeliveredNotificationCleaner`; the Mac does the same for
    /// its own). Called when the app comes to the front, a read marker moves
    /// or a chat opens. A push that arrives while this runs is kept.
    /// Limit: this runs only while the app does; one delivered while it is
    /// suspended stays until the next run (a server silent push would be
    /// needed). Touches no badge and logs no content.
    func removeDeliveredOfReadChats(model: AppModel, frontmost: Bool) {
        guard model.phase == .ready, let engine = model.engine else { return }
        var read = Set(model.readStates.values.filter { !$0.isBehind && !$0.isNew && $0.unread == 0 && $0.mentions == 0 }.map(\.chat))
        if frontmost, let open = model.selectedChat { read.insert(open) }
        guard !read.isEmpty else { return }
        let tribes = Set(model.conversations.filter(\.isTribe).map(\.chat))
        let known = Set(model.conversations.map(\.chat))
        let observed = Date.now
        Task {
            guard let contacts = try? await engine.contacts() else { return }
            let threads = Set(contacts.filter { read.contains($0.pubkey) && known.contains($0.pubkey) }.map {
                NotificationRoute.threadIdentifier(kind: tribes.contains($0.pubkey) ? .tribe : .contact, index: $0.childIndex)
            })
            guard !threads.isEmpty else { return }
            let center = UNUserNotificationCenter.current()
            center.getDeliveredNotifications { notifications in
                let delivered = notifications.map {
                    DeliveredNotification(
                        identifier: $0.request.identifier, threadIdentifier: $0.request.content.threadIdentifier,
                        date: $0.date, userInfo: $0.request.content.userInfo)
                }
                let ids = DeliveredNotificationCleaner.identifiers(removing: threads, from: delivered, observedAt: observed)
                if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            }
        }
    }

    func accountClosed() {
        model = nil
        registered = nil
        registeredStadeumKey = nil
        // The names go with the account: a push shows the generic line until
        // the next account opens. Pending writes are not waited for, but
        // each checks again that an account is open before it keeps anything.
        namesTask?.cancel()
        namesTask = nil
        if let config { PushNameDirectoryWriter.clear(store: UserDefaultsPushNameStore(suiteName: config.appGroup)) }
    }

    /// Keeps the names the notification extension shows (sphinx-ios-v2's
    /// childIndexes map, `PushNameDirectoryWriter`): on opening an account, on
    /// coming to the front and when a chat or its name changes. It stores
    /// local names only and does not depend on, or call, the hub registration.
    /// Needs the push key and the app group; without them nothing is written.
    func refreshNames() {
        guard let config, let model, model.phase == .ready, let engine = model.engine,
              let key = PushKey.loadOrCreate(in: KeychainPushKeyStore(accessGroup: config.keychainGroup))
        else { return }
        let chats = model.conversations
        let previous = namesTask
        namesTask = Task {
            await previous?.value
            await Task.detached { () -> Void in
                guard !Task.isCancelled, let contacts = try? await engine.contacts() else { return }
                PushNameDirectoryWriter.write(
                    PushNames.entries(contacts: contacts, chats: chats), pushKey: key, sealer: RNCryptorSealer(),
                    store: UserDefaultsPushNameStore(suiteName: config.appGroup))
            }.value
            // An account that closed meanwhile has its names cleared, not kept.
            if self.model == nil { PushNameDirectoryWriter.clear(store: UserDefaultsPushNameStore(suiteName: config.appGroup)) }
        }
    }

    func received(token data: Data) {
        let hex = PushToken.hex(data)
        token = hex
        #if DEBUG
        // `print`, not os_log, so Xcode's console shows it unredacted. Debug
        // builds only. The push key is never printed.
        print("[Peel push] APNs device token (\(config?.environment.rawValue ?? "unknown"), app \(config?.appID ?? "unknown")): \(hex)")
        #endif
        Task { await registerIfReady() }
        model?.boxes.registerPhone()
    }

    /// This phone, for a Stadeum server's notifications (`Boxes.phone`). Turning them on asks for
    /// notifications the first time, and says why when there can be none.
    private func phone(turningOn: Bool) async throws -> BoxPhone? {
        if turningOn {
            let allowed = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            guard allowed == true else { throw PeelError(String(localized: "Notifications are off for Peel in the iPhone's Settings.")) }
            guard token != nil, config != nil else { throw PeelError(String(localized: "Apple hasn't set up notifications for this iPhone yet. Try again in a minute.")) }
        }
        guard let config, let token else { return nil }
        return BoxPhone(token: token, appID: config.appID, sandbox: config.environment == .development)
    }

    func failed(_ error: any Error) {
        // Expected in the simulator and without the push capability in the App ID.
        Self.log.error("remote notification registration failed: \((error as NSError).code, privacy: .public)")
        #if DEBUG
        print("[Peel push] registration failed: \(error)")
        #endif
    }

    private func registerIfReady() async {
        guard let config, let token else { return }
        let registration = PushRegistration(token: token, appID: config.appID, environment: config.environment)

        // Register APNs wake target with linked Stadeum boxes (independent of Sphinx hub flag;
        // failures fall back cleanly to cursor-based pull).
        if let model, !model.boxes.links.isEmpty {
            let links = model.boxes.links
            let boxKey = "\(token)|\(links.map { $0.url.absoluteString }.sorted().joined(separator: ","))"
            if registeredStadeumKey != boxKey {
                await model.alerts.registerPushDevice(registration, platform: "ios", links: links)
                if model.alerts.pushRegistrationErrors.isEmpty {
                    registeredStadeumKey = boxKey
                }
            }
        }

        // The key exists before anything is registered, so the extension can read it.
        guard let key = PushKey.loadOrCreate(in: KeychainPushKeyStore(accessGroup: config.keychainGroup)) else {
            Self.log.error("the push key could not be kept")
            return
        }
        guard let engine = model?.engine, registered != token else { return }
        // The flag is checked inside as well; off, this sends nothing.
        if (try? await engine.registerPushToken(registration, pushKey: key)) == true { registered = token }
    }
}
