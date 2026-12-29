#if os(macOS)
import Foundation
import os

/// What a sandboxed Peel (TestFlight, the App Store) left in its container,
/// brought out once by the Mac download that replaces it (docs/mac-download.md),
/// which has the same bundle ID. The two share the Keychain group but not
/// their folders, so without this the account's words would sit in the
/// Keychain with no database beside them: `FreshInstall.run` would take the
/// launch for a new install, and `clearLeftovers` for what a deleted app
/// left, and either would wipe them.
///
/// The download build calls it first at launch, before anything reads or
/// writes Peel's folder or settings. Anything it cannot read, other than
/// what is not there, is an error, and the launch stops there: a refused
/// read must never pass for "nothing to bring out". The settings come
/// first, so their install marker keeps `FreshInstall` from wiping even if
/// the copy after them fails. Peel's folder comes whole (cloned, on APFS)
/// and lands under its name only once complete, marked as brought out. The
/// container is left as it was.
public enum SandboxedData {
    /// Set once the container's data has been brought out (or there was none).
    public static let doneKey = "dev.peel.sandboxedDataBroughtOut"
    /// Left in the copy of Peel's folder, so a launch that stopped before
    /// setting `doneKey` knows the folder outside is this copy.
    static let markerFile = ".brought-out-of-sandbox"
    private static let log = Logger(subsystem: "dev.peel.mac", category: "migration")

    /// When the launch must stop with something the person can act on.
    public enum Stop: Error, Equatable {
        /// A Peel with this bundle ID is running (the sandboxed one, most
        /// likely), and would be copied mid-write.
        case otherPeelRunning
        /// `~/Library/Application Support/Peel` already holds another
        /// build's data (one built from the repository), whose Keychain is
        /// not this one's.
        case otherDataOutside
    }

    /// Whether a sandboxed Peel must stop before `profile` is used: the Mac
    /// download holds this account outside the sandbox
    /// (`Profile.heldOutsideSandbox`). Its words are in the Keychain the two
    /// share, so `FreshInstall` would wipe them as a new install's (nothing
    /// in this container) or as leftovers, and a container a TestFlight
    /// build left behind holds an older copy of the account. The download
    /// itself never stops on its own marker.
    public static func heldOutside(_ profile: Profile, sandboxed: Bool) -> Bool {
        sandboxed && (try? profile.heldOutsideSandbox.read()).flatMap { $0 } != nil
    }

    /// What else comes along when nothing of it is outside yet, container
    /// path then outside path, both under `Library`: Talk's sessions and the
    /// web pane's stores (a sandboxed WebKit keeps them at the container's
    /// `WebKit`, one outside the sandbox under its bundle ID). Losing them
    /// costs web sign-ins at most, so a failure here is passed over.
    static func extras(bundleID: String) -> [(from: String, to: String)] {
        [("Application Support/talk_history", "Application Support/talk_history"),
         ("WebKit", "WebKit/\(bundleID)"),
         ("HTTPStorages/\(bundleID)", "HTTPStorages/\(bundleID)")]
    }

    /// Brings the container's data out, if a sandboxed Peel of `bundleID`
    /// left any. Returns whether it did. `othersRunning`: another process
    /// with this bundle ID is running. `hasAccount`: whether the shared
    /// Keychain still holds an account (so a stale `doneKey` does not skip
    /// migration while intentional `Profile.delete()` is still respected).
    @discardableResult
    public static func bringOut(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleID: String? = Bundle.main.bundleIdentifier,
        defaults: UserDefaults = .standard,
        othersRunning: Bool,
        hasAccount: () -> Bool = { KeychainSecretStore(account: "default").hasMnemonic }
    ) throws -> Bool {
        guard let bundleID else {
            log.info("bringOut: skipped (no bundleID)")
            return false
        }
        let done = defaults.bool(forKey: doneKey)
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        let container = library.appending(path: "Containers/\(bundleID)/Data/Library", directoryHint: .isDirectory)
        let peel = container.appending(path: "Application Support/Peel", directoryHint: .isDirectory)
        let outside = library.appending(path: "Application Support/Peel", directoryHint: .isDirectory)
        let containerHasDB = Storage.exists(in: peel.appending(path: "default", directoryHint: .isDirectory))
        let outsideHasDB = Storage.exists(in: outside.appending(path: "default", directoryHint: .isDirectory))
        log.info(
            "bringOut: start bundleID=\(bundleID, privacy: .public) doneKey=\(done, privacy: .public) othersRunning=\(othersRunning, privacy: .public) containerHasDB=\(containerHasDB, privacy: .public) outsideHasDB=\(outsideHasDB, privacy: .public)"
        )
        if done {
            guard containerHasDB, !outsideHasDB else {
                log.info("bringOut: skipped (doneKey=true, containerHasDB=\(containerHasDB, privacy: .public), outsideHasDB=\(outsideHasDB, privacy: .public))")
                return false
            }
            let accountPresent = hasAccount()
            guard accountPresent else {
                log.info("bringOut: skipped (doneKey=true, containerHasDB=true, outsideHasDB=false, hasAccount=false)")
                return false
            }
            log.warning("bringOut: overriding stale doneKey (containerHasDB=true, outsideHasDB=false, hasAccount=true)")
        }
        guard let kind = try fileType(at: peel) else {
            log.info("bringOut: no sandbox container Peel folder; marking done")
            defaults.set(true, forKey: doneKey)
            return false
        }
        var mergeIntoOutside = false
        if let outsideKind = try fileType(at: outside) {
            let hasMarker = try fileType(at: outside.appending(path: markerFile)) != nil
            if hasMarker && (outsideHasDB || !hasAccount()) {
                log.info("bringOut: outside folder already marked (outsideHasDB=\(outsideHasDB, privacy: .public)); marking done")
                defaults.set(true, forKey: doneKey)
                return false
            }
            // No account was left inside: the words are of the only one there is, outside. Replacing it would lose them.
            if outsideHasDB, hasAccount(), try fileType(at: peel.appending(path: "default/peel.sqlite")) == nil {
                log.info("bringOut: no account in the container; keeping the one outside")
                defaults.set(true, forKey: doneKey)
                return false
            }
            guard outsideKind == S_IFDIR, !outsideHasDB else {
                log.error(
                    "bringOut: stopping with otherDataOutside (outsideKind=\(outsideKind, privacy: .public), hasMarker=\(hasMarker, privacy: .public), outsideHasDB=\(outsideHasDB, privacy: .public))"
                )
                throw Stop.otherDataOutside
            }
            log.info("bringOut: outside folder has no default/peel.sqlite (hasMarker=\(hasMarker, privacy: .public)); merging container data")
            mergeIntoOutside = true
        }
        guard kind == S_IFDIR else { throw PeelError("\(peel.path) is not a folder") }
        guard !othersRunning else {
            log.error("bringOut: stopping with otherPeelRunning")
            throw Stop.otherPeelRunning
        }

        let settings = container.appending(path: "Preferences/\(bundleID).plist")
        if defaults.persistentDomain(forName: bundleID)?.isEmpty ?? true, let data = try contents(of: settings),
           let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           !values.isEmpty {
            defaults.setPersistentDomain(values, forName: bundleID)
        }
        if mergeIntoOutside {
            try copyIntoExisting(peel, to: outside, marking: true)
        } else {
            try copy(peel, to: outside, marking: true)
        }
        defaults.set(true, forKey: doneKey)
        for extra in extras(bundleID: bundleID) {
            let from = container.appending(path: extra.from), to = library.appending(path: extra.to)
            do {
                guard try fileType(at: from) == S_IFDIR, try fileType(at: to) == nil else { continue }
                try copy(from, to: to, marking: false)
            } catch {
                continue
            }
        }
        log.info("bringOut: migrated container data (merged=\(mergeIntoOutside, privacy: .public))")
        return true
    }

    /// Recovery choice for `Stop.otherDataOutside`: moves the existing
    /// `~/Library/Application Support/Peel` aside to a timestamped backup
    /// sibling, then brings TestFlight's data out cleanly. Returns the backup
    /// folder's URL. Restores the backup if copying fails.
    @discardableResult
    public static func useTestFlightData(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundleID: String? = Bundle.main.bundleIdentifier,
        defaults: UserDefaults = .standard,
        othersRunning: Bool,
        now: Date = Date()
    ) throws -> URL {
        guard !othersRunning else {
            log.error("useTestFlightData: stopping with otherPeelRunning")
            throw Stop.otherPeelRunning
        }
        let backup = try backupOutside(home: home, now: now)
        defaults.removeObject(forKey: doneKey)
        do {
            try bringOut(home: home, bundleID: bundleID, defaults: defaults, othersRunning: false, hasAccount: { true })
            log.info("useTestFlightData: backed up outside folder and migrated TestFlight data")
            return backup
        } catch {
            putBack(backup, home: home)
            throw error
        }
    }

    /// Recovery choice for `Stop.otherDataOutside`: moves the existing
    /// `~/Library/Application Support/Peel` aside to a timestamped backup
    /// sibling, wipes the shared Keychain entries for the default account,
    /// creates a fresh marked `Peel` folder, and marks migration done so Peel
    /// opens cleanly to Sign Up / Restore. Returns the backup folder's URL.
    @discardableResult
    public static func startFresh(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        defaults: UserDefaults = .standard,
        wiper: any KeychainWiping = SystemKeychainWiper(),
        now: Date = Date()
    ) throws -> URL {
        let backup = try backupOutside(home: home, now: now)
        let outside = home.appending(path: "Library/Application Support/Peel", directoryHint: .isDirectory)
        do {
            try wiper.deleteAll(services: FreshInstall.services)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try Data().write(to: outside.appending(path: markerFile))
            defaults.set(true, forKey: doneKey)
            defaults.set(true, forKey: FreshInstall.markerKey)
            log.info("startFresh: backed up outside folder, cleared Keychain, and marked fresh start")
            return backup
        } catch {
            putBack(backup, home: home)
            throw error
        }
    }

    /// Moves `~/Library/Application Support/Peel` to a unique timestamped
    /// sibling (`Peel.backup-<timestamp>`) so no existing data is deleted, and
    /// into it the conversations its Talk kept beside it
    /// (`Profile.sharedTalkHistory`): the account opened next takes in or
    /// removes any it finds there.
    static func backupOutside(home: URL, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let support = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        let outside = support.appending(path: "Peel", directoryHint: .isDirectory)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        var backup = support.appending(path: "Peel.backup-\(stamp)", directoryHint: .isDirectory)
        if try fileType(at: backup) != nil {
            backup = support.appending(path: "Peel.backup-\(stamp)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        }
        try fm.moveItem(at: outside, to: backup)
        try? fm.moveItem(at: support.appending(path: talkFolder), to: backup.appending(path: talkFolder))
        return backup
    }

    private static let talkFolder = "talk_history"

    /// Undoes `backupOutside`, unless something took the folder's place.
    private static func putBack(_ backup: URL, home: URL) {
        let fm = FileManager.default
        let support = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        let outside = support.appending(path: "Peel", directoryHint: .isDirectory)
        guard (try? fileType(at: outside)) == nil else { return }
        try? fm.moveItem(at: backup.appending(path: talkFolder), to: support.appending(path: talkFolder))
        try? fm.moveItem(at: backup, to: outside)
    }

    /// The file's bytes, nil only when it is not there.
    static func contents(of url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Whether `backupOutside` moved the database `folder` held aside. The
    /// build it belongs to has the words, in a Keychain of its own, and the
    /// backup opens with nothing else.
    static func isSetAside(_ folder: URL) -> Bool {
        let support = folder.deletingLastPathComponent().deletingLastPathComponent()
        let backups = try? FileManager.default.contentsOfDirectory(at: support, includingPropertiesForKeys: nil)
        return (backups ?? []).contains {
            $0.lastPathComponent.hasPrefix("Peel.backup-")
                && Storage.exists(in: $0.appending(path: folder.lastPathComponent, directoryHint: .isDirectory))
        }
    }

    /// Copies `from` to `to` by way of a partial copy beside it, renamed
    /// once complete; partials a stopped launch left are removed first.
    static func copy(_ from: URL, to: URL, marking: Bool) throws {
        let fm = FileManager.default
        let parent = to.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let prefix = ".\(to.lastPathComponent).copying-"
        for stale in try fm.contentsOfDirectory(atPath: parent.path) where stale.hasPrefix(prefix) {
            try fm.removeItem(at: parent.appending(path: stale))
        }
        let partial = parent.appending(path: prefix + UUID().uuidString)
        do {
            try fm.copyItem(at: from, to: partial)
            if marking { try Data().write(to: partial.appending(path: markerFile)) }
            try fm.moveItem(at: partial, to: to)
        } catch {
            try? fm.removeItem(at: partial)
            throw PeelError("could not copy \(from.path) out of the sandbox: \(error.localizedDescription)")
        }
    }

    /// Copies `from`'s entries into an existing directory `to` (which has no
    /// conflicting `default/peel.sqlite`) by way of a partial copy beside `to`,
    /// merging without overwriting existing items, then writes the marker once
    /// complete.
    static func copyIntoExisting(_ from: URL, to: URL, marking: Bool) throws {
        let fm = FileManager.default
        let parent = to.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let prefix = ".\(to.lastPathComponent).copying-"
        for stale in try fm.contentsOfDirectory(atPath: parent.path) where stale.hasPrefix(prefix) {
            try fm.removeItem(at: parent.appending(path: stale))
        }
        let partial = parent.appending(path: prefix + UUID().uuidString)
        defer { try? fm.removeItem(at: partial) }
        do {
            try fm.copyItem(at: from, to: partial)
            try mergeDirectory(partial, into: to)
            if marking { try Data().write(to: to.appending(path: markerFile)) }
        } catch {
            throw PeelError("could not copy \(from.path) out of the sandbox: \(error.localizedDescription)")
        }
    }

    /// Moves entries from `source` into `destination` without overwriting any
    /// file already present; merges subdirectories recursively.
    private static func mergeDirectory(_ source: URL, into destination: URL) throws {
        let fm = FileManager.default
        for item in try fm.contentsOfDirectory(atPath: source.path) where item != markerFile {
            let src = source.appending(path: item)
            let dst = destination.appending(path: item)
            if let dstKind = try fileType(at: dst) {
                if dstKind == S_IFDIR, try fileType(at: src) == S_IFDIR {
                    try mergeDirectory(src, into: dst)
                }
            } else {
                try fm.moveItem(at: src, to: dst)
            }
        }
    }
}

/// The file type at `url` (`S_IFDIR`, `S_IFLNK`, …), not following a link;
/// nil only when there is nothing there. Any other failure throws.
func fileType(at url: URL) throws -> mode_t? {
    var info = stat()
    if lstat(url.path, &info) == 0 { return info.st_mode & S_IFMT }
    if errno == ENOENT { return nil }
    throw PeelError("could not look at \(url.path): \(String(cString: strerror(errno)))")
}
#endif
