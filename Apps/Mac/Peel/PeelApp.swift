import SwiftUI
import os
import PeelCore
import PeelUI
import LiveKit

@main
struct PeelApp: App {
    @State private var model: AppModel
    @AppStorage(AppearanceMode.key) private var appearance = AppearanceMode.defaultValue
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private static let migrationLog = Logger(subsystem: "dev.peel.mac", category: "migration")
    #endif

    init() {
        // Everything this process creates (database, journal) is private to the user.
        umask(0o077)
        #if os(macOS)
        let isSandboxed = MacUpdate.isSandboxed
        let feed = MacUpdate.feed
        let doneKey = UserDefaults.standard.bool(forKey: SandboxedData.doneKey)
        Self.migrationLog.info(
            "launch: isSandboxed=\(isSandboxed, privacy: .public) feed=\(feed?.absoluteString ?? "nil", privacy: .public) doneKey=\(doneKey, privacy: .public) bundleID=\(Bundle.main.bundleIdentifier ?? "nil", privacy: .public)"
        )
        // Before anything reads or writes Peel's folder or settings (crash
        // recording writes into the folder): the download build brings out
        // what the sandboxed Peel it replaces left, or the Keychain they
        // share would be wiped as a fresh install's.
        if feed != nil { Self.bringOutSandboxedData() }
        // A sandboxed Peel (TestFlight) on a Mac where the download holds the
        // account: stop before `FreshInstall` could wipe its words.
        if isSandboxed { Self.stopIfTheDownloadHoldsTheAccount() }
        #endif
        // Then crash recording starts before anything that could crash, and
        // before the model, which reads how the last run ended.
        CrashRecorder.install()
        // Earlier builds asked for model lists through the shared session; its cache goes.
        Task.detached(priority: .utility) { URLCache.shared.removeAllCachedResponses() }
        _model = State(initialValue: AppModel(platform: .mac()))
        // At info and below LiveKit logs the server it connects to.
        LiveKitSDK.setLogLevel(.warning)
        #if os(macOS)
        // One main window: its tab bar's "+" would open a second.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Quits here, before any window, when asked for where it is refused.
        _ = Offscreen.drive
        #endif
    }

    #if os(macOS)
    /// `SandboxedData.bringOut`, or a stop: opening without the data would
    /// wipe the account's words from the Keychain the sandboxed Peel shares.
    private static func bringOutSandboxedData() {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = Bundle.main.bundleIdentifier.map {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).contains { $0.processIdentifier != me }
        } ?? false
        Self.migrationLog.info("bringOutSandboxedData: starting othersRunning=\(others, privacy: .public)")
        do {
            let broughtOut = try SandboxedData.bringOut(othersRunning: others)
            Self.migrationLog.info("bringOutSandboxedData: finished broughtOut=\(broughtOut, privacy: .public)")
        } catch SandboxedData.Stop.otherDataOutside {
            Self.migrationLog.warning("bringOutSandboxedData: conflicting data outside; prompting user")
            Self.resolveOtherDataOutside(othersRunning: others)
        } catch {
            Self.migrationLog.error("bringOutSandboxedData: failed error=\(String(describing: error), privacy: .public)")
            Self.showMigrationErrorAndExit(error)
        }
    }

    /// When `~/Library/Application Support/Peel` already holds a conflicting
    /// `default/peel.sqlite`, lets the person choose between TestFlight's data,
    /// starting fresh (Sign up or restore), or quitting. Both recovery choices
    /// back up the existing folder to a timestamped sibling before continuing.
    private static func resolveOtherDataOutside(othersRunning: Bool) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Existing Peel data found")
        alert.informativeText = String(localized: "Another Peel's data is in ~/Library/Application Support/Peel. Either option below keeps a backup copy of that folder. Sign up or restore also removes the twelve words and other keys Peel keeps on this Mac. Without the words written down, their account can't be brought back.")
        alert.addButton(withTitle: String(localized: "Use TestFlight data"))
        alert.addButton(withTitle: String(localized: "Sign up or restore")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Quit"))
        NSApplication.shared.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            do {
                let backup = try SandboxedData.useTestFlightData(othersRunning: othersRunning)
                Self.migrationLog.info("resolveOtherDataOutside: chose TestFlight data; backed up to \(backup.lastPathComponent, privacy: .public)")
            } catch {
                Self.migrationLog.error("resolveOtherDataOutside: useTestFlightData failed error=\(String(describing: error), privacy: .public)")
                Self.showMigrationErrorAndExit(error)
            }
        case .alertSecondButtonReturn:
            do {
                let backup = try SandboxedData.startFresh()
                try? KeychainSecretStore(account: "default").deleteMnemonic()
                Self.migrationLog.info("resolveOtherDataOutside: chose Sign up or restore; backed up to \(backup.lastPathComponent, privacy: .public)")
            } catch {
                Self.migrationLog.error("resolveOtherDataOutside: startFresh failed error=\(String(describing: error), privacy: .public)")
                Self.showMigrationErrorAndExit(error)
            }
        default:
            Self.migrationLog.info("resolveOtherDataOutside: user chose Quit")
            exit(0)
        }
    }

    private static func showMigrationErrorAndExit(_ error: any Error) -> Never {
        let alert = NSAlert()
        switch error {
        case SandboxedData.Stop.otherPeelRunning:
            alert.messageText = String(localized: "Quit the other Peel first")
        default:
            alert.messageText = String(localized: "Couldn't bring over your data")
            alert.informativeText = String(describing: error)
        }
        NSApplication.shared.activate()
        alert.runModal()
        exit(1)
    }

    /// `SandboxedData.heldOutside`: offers the download and quits.
    private static func stopIfTheDownloadHoldsTheAccount() {
        guard UserDefaults.standard.string(forKey: "profile") == nil,
              let profile = try? Profile(name: "default", kind: .app) else { return }
        let held = SandboxedData.heldOutside(profile, sandboxed: true)
        Self.migrationLog.info("stopIfTheDownloadHoldsTheAccount: heldOutside=\(held, privacy: .public)")
        guard held else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Peel is set up outside the App Store on this Mac")
        alert.informativeText = String(localized: "Open the Peel you downloaded.")
        alert.addButton(withTitle: String(localized: "Download"))
        alert.addButton(withTitle: String(localized: "Quit"))
        NSApplication.shared.activate()
        if alert.runModal() == .alertFirstButtonReturn, let download = MacUpdate.download {
            NSWorkspace.shared.open(download)
        }
        exit(0)
    }
    #endif

    var body: some Scene {
        // One main window (the web pane, the viewer and the selection are
        // the app's, not a window's): New Window brings it to the front.
        WindowGroup(id: MainWindow.id, for: MainWindow.Key.self) { _ in
            RootView()
                .environment(model)
                .tint(Theme.accent)
                #if os(macOS)
                // On macOS, `NSApp.appearance` owns the app-wide override:
                // `.preferredColorScheme(nil)` does not clear a prior non-nil
                // override on the hosting NSWindow until a later redraw.
                .onChange(of: appearance, initial: true) { _, mode in
                    mode.applyToApplication()
                }
                .frame(minWidth: 760, minHeight: 460)
                #else
                .preferredColorScheme(appearance.colorScheme)
                #endif
                .task {
                    #if os(macOS)
                    delegate.model = model
                    #endif
                    await model.start()
                }
                .task { await model.lockWhenIdle() }
                #if os(macOS)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.becameActive()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    model.leftForeground()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.willTerminate()
                }
                // The Mac asleep is not in use; waking works the lease out again.
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
                    model.systemWillSleep()
                }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                    model.systemDidWake()
                }
                #endif
        } defaultValue: {
            .main
        }
        #if os(macOS)
        // A `peel://` link opens no window of any scene here (a second main
        // window would show the sidebar and none of the app's web pane):
        // `AppDelegate` opens it in the main window there is.
        .handlesExternalEvents(matching: [])
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .commands {
            // The download build only: TestFlight and the App Store update the others.
            CommandGroup(after: .appInfo) {
                if MacUpdater.shared.feed != nil {
                    Button("Check for Updates…") {
                        Task { await MacUpdater.shared.check(asked: true) }
                    }
                }
            }
            CommandGroup(replacing: .newItem) {
                MainWindow.MenuItem()
            }
            // The account screen stands in for Settings. Guarded in the
            // action, not `.disabled`: a command does not follow the model.
            CommandGroup(replacing: .appSettings) {
                Button("Account…") {
                    if model.phase == .ready { model.destination = .account }
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appSettings) {
                DictationMenuItem()
            }
            // ⌘F from wherever the cursor is (`AppModel.find`). Never
            // `.disabled` by the model: a command does not follow it.
            CommandGroup(after: .textEditing) {
                Button("Find…") { model.find() }
                    .keyboardShortcut("f", modifiers: .command)
            }
            // ⌥⇧↓ and ⌥⇧↑ from anywhere in the window, as ⌘F; guarded in
            // `AppModel.takesCommands` for the same reason.
            CommandMenu("Go") {
                Button("Next Unread Chat") { model.openUnread(by: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.option, .shift])
                Button("Previous Unread Chat") { model.openUnread(by: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.option, .shift])
            }
            #if DEBUG
            // Makes a crash record to look at. Run Peel without a debugger
            // attached (not from Xcode's Run): the crash reporter is off under one.
            CommandMenu("Debug") {
                Button("Force Test Crash") { Diagnostics.forceTestCrash() }
            }
            #endif
            CommandGroup(after: .windowArrangement) {
                if CallTest.config(for: model) != nil { CallTestMenuItem() }
            }
        }
        #endif

        #if os(macOS)
        // Dictation History: what was dictated, to copy again.
        Window("Dictation History", id: DictationHistoryView.id) {
            DictationHistoryView()
                .environment(model)
                .tint(Theme.accent)
        }
        .defaultSize(width: 560, height: 520)
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        // Dictation's Vocabulary: the words it puts right, from the memory graph.
        Window("Dictation Vocabulary", id: DictationVocabularyView.id) {
            DictationVocabularyView()
                .environment(model)
                .tint(Theme.accent)
        }
        .defaultSize(width: 560, height: 560)
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        // The call you are on: 960 × 640 at first, then where you left it.
        Window("Call", id: CallWindow.id) {
            CallWindow()
                .environment(model)
                .tint(Theme.accent)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)
        .commandsRemoved()
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        // Talk to Jamie: a voice call with a linked box's agent (docs/talk.md).
        Window("Talk to Jamie", id: TalkWindow.id) {
            TalkWindow()
                .environment(model)
                .tint(Theme.accent)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 400, height: 600)
        .commandsRemoved()
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)
        // Open at launch only for the dev setting's `-talkAtLaunch`.
        .defaultLaunchBehavior(model.talk.home != nil ? .presented : .suppressed)

        // Development only; never listed, restored or opened without
        // `-callTestToken` and a development profile.
        Window("Test Room", id: CallTest.windowID) {
            if let config = CallTest.config(for: model) { CallTestView(url: config.url, token: config.token) }
        }
        .commandsRemoved()
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(CallTest.config(for: model) != nil ? .presented : .suppressed)
        #endif
    }
}

/// The one main window: a group of windows that only ever shows `.main`,
/// so opening it again brings the open one to the front.
enum MainWindow {
    static let id = "main"

    enum Key: String, Codable, Hashable { case main }

    #if os(macOS)
    /// File › New Window (⌘N): the main window to the front, or opened
    /// again once it has been closed, never a second one.
    struct MenuItem: View {
        @Environment(\.openWindow) private var openWindow

        var body: some View {
            Button("New Window") { openWindow(id: MainWindow.id, value: Key.main) }
                .keyboardShortcut("n", modifiers: .command)
        }
    }
    #endif
}

#if os(macOS)
/// Holds a quit until the call you are on has left its room, so the others
/// see you go at once rather than when the server gives up on you.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel? {
        didSet {
            model?.phaseChanged = { [weak model] phase in
                DictationController.shared.accountChanged(unlocked: phase == .ready)
                // The download marks the account it holds, for a sandboxed Peel (`SandboxedData.heldOutside`).
                if phase == .ready, MacUpdate.feed != nil, let profile = model?.profile, profile.kind == .app {
                    try? profile.heldOutsideSandbox.write(Data("1".utf8))
                }
            }
            openLinks()
        }
    }
    private var quitting = false
    /// Links opened before the model was here (one that launched Peel).
    private var links: [URL] = []

    /// A `peel://` link (`AppModel.openPeelLink`): the only scheme Peel
    /// registers (`scripts/bundle-app.sh`).
    func application(_ application: NSApplication, open urls: [URL]) {
        links += urls
        openLinks()
    }

    private func openLinks() {
        guard let model else { return }
        for url in links { _ = model.openPeelLink(url) }
        links = []
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Offscreen.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppearanceMode.from(rawValue: UserDefaults.standard.string(forKey: AppearanceMode.key)).applyToApplication()
        OffscreenDriver.start { [weak self] in self?.model }
        // System-wide dictation: starts its hotkey once its permissions are in,
        // and keeps each dictation in the open account's History.
        DictationController.shared.history = { [weak self] in self?.model?.unlockedStorage }
        DictationController.shared.start()
        RecordingController.sweepLeftovers()
        MacUpdater.shared.start()
        StatusBarController.shared.start()
        // A key press, click or scroll in Peel's windows is use, which puts
        // the PIN timeout off.
        NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated { self?.model?.noteActivity() }
            return event
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.calls.call != nil || model.calls.leaving != nil || model.talk.home != nil
                || model.talk.leaving != nil else {
            return .terminateNow
        }
        quitting = false
        // Whichever comes first: the goodbye, or two seconds, so a quit
        // never waits on a dead network.
        Task {
            await model.calls.end()
            await model.talk.end()
            quit(sender)
        }
        Task { try? await Task.sleep(for: .seconds(2)); quit(sender) }
        return .terminateLater
    }

    private func quit(_ sender: NSApplication) {
        guard !quitting else { return }
        quitting = true
        sender.reply(toApplicationShouldTerminate: true)
    }
}

extension NSApplication {
    /// Quits from a `Task`. `terminate` called straight from one holds the
    /// main queue while it waits for `applicationShouldTerminate`'s reply,
    /// so the goodbye and its two-second limit never run and Peel freezes.
    /// The run loop calls it off that queue.
    func terminateFromTask() {
        RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
    }
}
#endif

struct RootView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif
    /// Voice Mode's screen in place of the standard one; its grid icon turns it off.
    @AppStorage(VoiceModeSetting.key) private var voiceMode = VoiceModeSetting.defaultValue

    /// The phase last drawn, so an unlock can be told from other changes.
    @State private var drawnPhase = AppModel.Phase.loading

    /// Only an unlock animates: the lock fades out as the window fades in,
    /// over 200 ms, opacity only. Every other change of phase cuts (Forget
    /// on the lock included: the transitions carry no animation of their own).
    var body: some View {
        ZStack {
            switch model.phase {
            case .loading:
                PeelSpinner(size: 32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .locked:
                LockView()
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            case .onboarding:
                OnboardingView()
            case .ready:
                Group {
                    if voiceMode {
                        VoiceModeScreen { voiceMode = false }
                    } else {
                        standard
                    }
                }
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .animation(drawnPhase == .locked && model.phase == .ready ? .arrive(0.2) : nil, value: model.phase)
        .onChange(of: model.phase, initial: true) { _, phase in drawnPhase = phase }
        #if os(macOS)
        .onAppear {
            StatusBarController.shared.openMainWindow = { openWindow(id: MainWindow.id, value: MainWindow.Key.main) }
        }
        #endif
    }

    private var standard: some View {
        MainView()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if DictationController.shared.showsOffer { DictationOffer() }
                    if model.notifier.offersPermission { NotificationOffer() }
                }
            }
    }
}

extension AppearanceMode {
    /// SwiftUI colour scheme override (`nil` follows macOS System Settings).
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var label: String {
        switch self {
        case .system: String(localized: "Default")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    #if os(macOS)
    /// AppKit appearance override so window chrome, menus, sheets and returning
    /// to Default update immediately alongside SwiftUI.
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor func applyToApplication() {
        NSApp.appearance = nsAppearance
    }
    #endif
}
