import Foundation
import UniformTypeIdentifiers
@testable import PeelCore
@testable import PeelUI

extension Platform {
    /// A machine that does nothing, for an `AppModel` in a test. Give the
    /// model a temporary profile too: with none it opens the account in use.
    @MainActor static func stub(suspendsInBackground: Bool = false, agent: (any AgentHost)? = nil) -> Platform {
        Platform(
            presence: StubPresence(),
            files: StubFiles(),
            pasteboard: StubPasteboard(),
            playback: StubPlayback(),
            web: { _ in StubWeb() },
            calls: StubCalls(),
            agent: agent,
            opensFirstChat: false,
            suspendsInBackground: suspendsInBackground
        )
    }
}

private struct StubPresence: AppPresence {
    var isFrontmost: Bool { true }
    var postsNotifications: Bool { false }
    var badgeFollowsPushWhileAway: Bool { false }
    func activate() {}
    func showBadge(_ count: Int) {}
    func openNotificationSettings() {}
    func playSound(named name: String) {}
}

private struct StubFiles: FilePicking {
    func open(prompt: String?, multiple: Bool, directories: Bool, types: [UTType]) -> [URL]? { nil }
    func saveLocation(named name: String) -> URL? { nil }
    func saveDirectory(prompt: String?) -> URL? { nil }
    func reveal(_ file: URL) {}
}

private struct StubPasteboard: Pasteboard {
    func copyImage(at file: URL) -> Bool { false }
    func clearSecret() {}
}

private struct StubPlayback: Playback {
    func play(_ id: Int64, file: URL) {}
    func closeFullScreen() {}
    func stop() {}
}

private final class StubWeb: WebPresenting {
    func openDocument(_ file: URL, named name: String) async throws {}
    func forgetWebsiteData() async {}
}

private struct StubCalls: CallProvider {
    var unavailable: String? { "no calls in test" }
    func join(_ ticket: CallTicket, link: CallLink, chat: String, title: String, camera: Bool, stay: Bool, includePeelWindows: Bool) throws -> any OngoingCall {
        throw PeelError("no calls")
    }
}
