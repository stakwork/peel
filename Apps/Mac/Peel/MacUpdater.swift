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
    /// Runs app shutdown (`model.willTerminate()`) if the restart-to-update
    /// fallback timer has to exit directly because macOS ignored or stalled
    /// `NSApp.terminate(nil)`.
    var onFallbackTerminate: (@MainActor () -> Void)?

    private struct PendingInstall {
        let current: URL
        let new: URL
    }

    private var started = false
    private var checking = false
    private var downloading = false
    private var reportOutcome = false
    private var pendingInstall: PendingInstall?
    private var terminating = false
    private var replaceLaunched = false
    private static let log = Logger(subsystem: "dev.peel.mac", category: "update")
    /// Fallback exit delay if macOS ignores or stalls `NSApp.terminate(nil)`
    /// (exceeds `applicationShouldTerminate`'s 2 s call-end cap).
    private static let terminateFallbackDelay: Duration = .seconds(5)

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
        guard let feed, pendingInstall == nil else { return }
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
            beginRestartToUpdate(current: app, new: new)
        } catch {
            Self.log.error("update: \(String(describing: error), privacy: .public)")
            if reportOutcome { _ = alert(String(localized: "Couldn't update Peel"), detail: String(describing: error)) }
        }
    }

    /// Hides Peel's windows immediately, defers `NSApp.terminate(nil)` to the
    /// next run-loop turn so `NSAlert.runModal()` finishes tearing down its
    /// modal session first, and arms a fallback exit if macOS ignores or stalls
    /// termination. The background swap script (`MacUpdate.replace`) is not
    /// spawned here — it starts only once shutdown is underway
    /// (`launchPendingInstallIfNeeded`).
    private func beginRestartToUpdate(current: URL, new: URL) {
        pendingInstall = PendingInstall(current: current, new: new)
        replaceLaunched = false
        NSApp.hide(nil)
        for window in NSApp.windows {
            window.orderOut(nil)
        }
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.terminateFallbackDelay)
            guard let self, !self.terminating else { return }
            Self.log.warning("update: NSApp.terminate did not complete in time; running fallback exit")
            self.noteTerminating()
            self.onFallbackTerminate?()
            self.launchPendingInstallIfNeeded()
            exit(0)
        }
    }

    /// Marks that macOS shutdown (`applicationWillTerminate`) has started,
    /// disarming the restart-to-update fallback timer.
    func noteTerminating() {
        terminating = true
    }

    /// Spawns the background swap script at most once, only after shutdown is
    /// actually underway, so a cancelled or refused quit never leaves an armed
    /// `/bin/sh` script watching this PID.
    func launchPendingInstallIfNeeded() {
        guard !replaceLaunched, let pending = pendingInstall else { return }
        replaceLaunched = true
        pendingInstall = nil
        do {
            try MacUpdate.replace(pending.current, with: pending.new, after: getpid())
        } catch {
            Self.log.error("update replace failed: \(String(describing: error), privacy: .public)")
            try? FileManager.default.removeItem(at: pending.new.deletingLastPathComponent())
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
