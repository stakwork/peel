import AppKit
import Foundation
import PeelCore
import PeelUI

// The Mac's side of `Platform`: what the model asks of AppKit, LiveKit,
// WebKit and AVKit, which it never imports itself.

extension Platform {
    /// A new set each call: the app makes its one model with it.
    static func mac() -> Platform {
        Platform(
            presence: MacPresence(), files: FilePanels(), pasteboard: ClipboardPasteboard(),
            playback: MediaPlayback.shared, web: { WebPane(profile: $0) }, calls: LiveKitCalls(),
            agent: MacAgent(),
            // The Mac says it is in use; it registers no push token.
            sendsActiveLease: true,
            // The PIN at launch, then not again while Peel runs.
            locksOnlyAtLaunch: true
        )
    }
}

/// Peel among the Mac's apps: `NSApplication` and its Dock tile.
struct MacPresence: AppPresence {
    /// Retained speaker so `AVSpeechSynthesizer` finishes queued alert utterances.
    @MainActor private static let alertSpeaker = VoiceSpeaker()

    var isFrontmost: Bool { NSApplication.shared.isActive }

    var postsNotifications: Bool { Bundle.main.bundleURL.pathExtension == "app" && !Offscreen.isOn }

    var badgeFollowsPushWhileAway: Bool { false }

    func activate() {
        NSApplication.shared.activate()
    }

    func showBadge(_ count: Int) {
        NSApp.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
    }

    /// Peel's page in System Settings > Notifications.
    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }

    func playSound(named name: String) {
        if name.isEmpty { NSSound.beep() } else { NSSound(named: name)?.play() }
    }

    func speakAlert(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Self.alertSpeaker.speak([trimmed], rate: 1.0)
    }
}

extension MenuPresenter: MenuHosting {
    /// The key window; with none (Peel not active, as when checked
    /// offscreen), the window the key press came to.
    var hostsKeyWindow: Bool {
        guard let window = NSApp.keyWindow ?? NSApp.currentEvent?.window else { return false }
        return window === hostWindow
    }
}

extension MediaPlayback: Playback {}

extension WebPane: WebPresenting {}

/// Calls over LiveKit, each a `CallSession`.
struct LiveKitCalls: CallProvider {
    func join(_ ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool, includePeelWindows: Bool) -> any OngoingCall {
        CallSession(ticket: ticket, link: link, chat: chat, title: title, camera: camera, stay: stay, includePeelWindows: includePeelWindows)
    }

    func talk(_ ticket: TalkTicket, home: TalkHome) -> any TalkMedia {
        TalkSession(ticket: ticket, home: home)
    }
}

extension CallSession: OngoingCall {}

extension CallStore {
    /// The call you are on, with its media, for the call window and the
    /// sidebar's bar.
    var session: CallSession? { call as? CallSession }
}

extension AppModel {
    /// The web pane beside the chat: on the Mac, always a `WebPane`
    /// (`Platform.mac()`).
    var web: WebPane { webPresenter as! WebPane }
}
