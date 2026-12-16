import SwiftUI
import PeelCore
import PeelUI
import LiveKit

@main
struct PeelApp: App {
    @State private var model: AppModel
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    #endif

    init() {
        // First: crash recording starts before anything that could crash, and
        // before the model, which reads how the last run ended.
        CrashRecorder.install()
        _model = State(initialValue: AppModel(platform: .mac()))
        // Everything this process creates (database, journal) is private to the user.
        umask(0o077)
        // At info and below LiveKit logs the server it connects to.
        LiveKitSDK.setLogLevel(.warning)
        #if os(macOS)
        // One main window: its tab bar's "+" would open a second.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Quits here, before any window, when asked for where it is refused.
        _ = Offscreen.drive
        #endif
    }

    var body: some Scene {
        // One main window (the web pane, the viewer and the selection are
        // the app's, not a window's): New Window brings it to the front.
        WindowGroup(id: MainWindow.id, for: MainWindow.Key.self) { _ in
            RootView()
                .environment(model)
                .tint(Theme.accent)
                .preferredColorScheme(.dark)
                #if os(macOS)
                .frame(minWidth: 760, minHeight: 460)
                #endif
                .task {
                    #if os(macOS)
                    delegate.model = model
                    #endif
                    await model.registerMessagingPlugins()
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
            model?.phaseChanged = { DictationController.shared.accountChanged(unlocked: $0 == .ready) }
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
        OffscreenDriver.start { [weak self] in self?.model }
        // System-wide dictation: starts its hotkey once its permissions are in,
        // and keeps each dictation in the open account's History.
        DictationController.shared.history = { [weak self] in self?.model?.unlockedStorage }
        DictationController.shared.start()
        RecordingController.sweepLeftovers()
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
#endif

struct RootView: View {
    @Environment(AppModel.self) private var model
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
