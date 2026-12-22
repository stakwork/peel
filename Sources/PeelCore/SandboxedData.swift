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
    /// Entries that may sit in `~/Library/Application Support/Peel` without
    /// representing an account (for example `Diagnostics/`, created by
    /// `CrashRecorder.install()`).
    private static let ignorableOutsideEntries: Set<String> = ["Diagnostics", ".DS_Store", markerFile]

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
            guard outsideKind == S_IFDIR, try onlyIgnorableEntries(in: outside) else {
                log.error(
                    "bringOut: stopping with otherDataOutside (outsideKind=\(outsideKind, privacy: .public), hasMarker=\(hasMarker, privacy: .public), outsideHasDB=\(outsideHasDB, privacy: .public))"
                )
                throw Stop.otherDataOutside
            }
            log.info("bringOut: outside folder has no account data (hasMarker=\(hasMarker, privacy: .public)); merging container data")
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

    /// Whether `directory` is empty or holds only non-account items
    /// (`Diagnostics/`, `.DS_Store`, `.brought-out-of-sandbox`).
    private static func onlyIgnorableEntries(in directory: URL) throws -> Bool {
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return entries.allSatisfy { ignorableOutsideEntries.contains($0) }
    }

    /// The file's bytes, nil only when it is not there.
    static func contents(of url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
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

    /// Copies `from`'s entries into an existing directory `to` (which holds
    /// only non-account items such as `Diagnostics/`) by way of a partial copy
    /// beside `to`, skipping entries already present in `to`, then writes the
    /// marker once complete.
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
            for item in try fm.contentsOfDirectory(atPath: partial.path) where item != markerFile {
                let destination = to.appending(path: item)
                if try fileType(at: destination) == nil {
                    try fm.moveItem(at: partial.appending(path: item), to: destination)
                }
            }
            if marking { try Data().write(to: to.appending(path: markerFile)) }
        } catch {
            throw PeelError("could not copy \(from.path) out of the sandbox: \(error.localizedDescription)")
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
