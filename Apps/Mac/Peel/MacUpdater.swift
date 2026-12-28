import AppKit
import os
import PeelCore

/// Updates for the Mac download (`MacUpdate`, docs/mac-download.md): a look
/// at the feed at launch and once a day, and Check for Updates… in the Peel
/// menu. Off where there is no feed: TestFlight and App Store builds
/// (sandboxed, and updated by Apple) and builds from this repository.
@MainActor
final class MacUpdater {
    static let shared = MacUpdater()

    /// The download build's feed (`MacUpdate.feed`); nil in every other build.
    let feed = MacUpdate.feed
    private var started = false
    private var checking = false
    private var downloading = false
    private var reportOutcome = false
    private static let log = Logger(subsystem: "dev.peel.mac", category: "update")

    /// Looks at the feed now and once a day after.
    func start() {
        guard feed != nil, !started else { return }
        started = true
        Task {
            while !Task.isCancelled {
                await check(asked: false)
                try? await Task.sleep(for: .seconds(24 * 60 * 60))
            }
        }
    }

    /// Looks for a newer build. With one, downloads and checks it, then asks
    /// to restart into it; where Peel cannot replace itself, offers the disk
    /// image instead. `asked`: from the menu, so "up to date", "downloading"
    /// and a failure are said too.
    func check(asked: Bool) async {
        guard let feed else { return }
        if downloading {
            if asked {
                reportOutcome = true
                _ = alert(
                    String(localized: "Downloading Peel update"),
                    detail: String(localized: "A new version of Peel is already downloading in the background. Peel will ask you to restart when it's ready.")
                )
            }
            return
        }
        if checking {
            if asked { reportOutcome = true }
            return
        }
        checking = true
        reportOutcome = asked
        defer {
            checking = false
            downloading = false
            reportOutcome = false
        }
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init) ?? 0
        do {
            guard let release = try await MacUpdate.newer(than: build, feed: feed) else {
                if reportOutcome { _ = alert(String(localized: "Peel is up to date")) }
                return
            }
            let app = Bundle.main.bundleURL
            guard MacUpdate.canReplace(app) else {
                if alert(String(localized: "A new Peel is ready"), buttons: [String(localized: "Download"), String(localized: "Later")]) {
                    NSWorkspace.shared.open(release.dmg)
                }
                return
            }
            let bundleID = Bundle.main.bundleIdentifier ?? ""
            downloading = true
            let download = Task.detached { try await MacUpdate.fetch(release, bundleID: bundleID) }
            if reportOutcome {
                _ = alert(
                    String(localized: "Downloading Peel update"),
                    detail: String(localized: "A new version of Peel is downloading in the background. Peel will ask you to restart when it's ready.")
                )
            }
            let new = try await download.value
            downloading = false
            guard alert(String(localized: "A new Peel is ready"), buttons: [String(localized: "Restart to Update"), String(localized: "Later")]) else {
                try? FileManager.default.removeItem(at: new.deletingLastPathComponent())
                return
            }
            try MacUpdate.replace(app, with: new, after: getpid())
            NSApp.terminateFromTask()
        } catch {
            Self.log.error("update: \(String(describing: error), privacy: .public)")
            if reportOutcome { _ = alert(String(localized: "Couldn't update Peel"), detail: String(describing: error)) }
        }
    }

    /// Shows an alert; true when its first button was chosen.
    private func alert(_ title: String, detail: String? = nil, buttons: [String] = []) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        if let detail { alert.informativeText = detail }
        for button in buttons { alert.addButton(withTitle: button) }
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}
