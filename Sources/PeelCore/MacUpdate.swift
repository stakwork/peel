#if os(macOS)
import Foundation
import Security

/// Updates for the Mac download (docs/mac-download.md), which TestFlight
/// does not update. Each download build publishes a GitHub Release with the
/// app zipped, a disk image, and `latest.json`, the feed: `{ build, zip,
/// dmg }`. The app reads the feed of the latest release (its Info.plist's
/// `PeelUpdateFeed`); a newer build is downloaded, unpacked and checked to
/// be Peel, notarized and signed as this Peel is (`verify`), then swapped in
/// once Peel has quit and checked again in place (`replace`), and opened.
public enum MacUpdate {
    /// One download build, as its release's `latest.json` names it.
    public struct Release: Decodable, Equatable, Sendable {
        public let build: Int
        /// The app, zipped with `ditto`: what an update unpacks.
        public let zip: URL
        /// The disk image a person opens by hand, when Peel cannot replace itself.
        public let dmg: URL
    }

    /// Whether this process runs in the App Sandbox, from its own
    /// entitlements (an environment variable could be set by whoever starts it).
    public static let isSandboxed: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
    }()

    /// The feed of the download build: Info.plist's `PeelUpdateFeed`, which
    /// only that build sets (Apps/Config/DeveloperID.xcconfig), outside the
    /// sandbox. Nil in every other build: TestFlight and App Store builds
    /// are updated by Apple, builds from the repository by their builder.
    public static let feed: URL? = {
        guard !isSandboxed, let value = Bundle.main.object(forInfoDictionaryKey: "PeelUpdateFeed") as? String,
              !value.isEmpty else { return nil }
        return URL(string: value)
    }()

    /// The latest download's disk image (Info.plist's `PeelDownload`, in every build).
    public static let download: URL? = (Bundle.main.object(forInfoDictionaryKey: "PeelDownload") as? String)
        .flatMap { $0.isEmpty ? nil : URL(string: $0) }

    /// The release `feed` names, when its build is newer than `build`.
    public static func newer(than build: Int, feed: URL, session: URLSession = .shared) async throws -> Release? {
        let (data, response) = try await session.data(from: feed)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 else {
            throw PeelError("the update feed answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return try newer(than: build, in: data, feed: feed)
    }

    /// Refuses a feed whose files are not the feed's own repository's
    /// release assets: the disk image is opened in the browser unchecked.
    static func newer(than build: Int, in data: Data, feed: URL) throws -> Release? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard let releases = feed.path.range(of: "/releases/") else { throw PeelError("the update feed is not a release's") }
        let assets = feed.path[..<releases.upperBound] + "download/"
        for url in [release.zip, release.dmg] {
            let url = url.standardized
            guard url.scheme == "https", url.host == feed.host, url.path.hasPrefix(assets) else {
                throw PeelError("the update feed names \(url.absoluteString), not one of this repository's releases")
            }
        }
        return release.build > build ? release : nil
    }

    /// Downloads `release`, unpacks it in a folder of its own, and checks it
    /// (`verify`). Returns the new app.
    public static func fetch(_ release: Release, bundleID: String, session: URLSession = .shared) async throws -> URL {
        let (zip, response) = try await session.download(from: release.zip)
        defer { try? FileManager.default.removeItem(at: zip) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw PeelError("the update's download answered \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "peel-update-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let ditto = Process()
            ditto.executableURL = URL(filePath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", zip.path, folder.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else { throw PeelError("the update could not be unpacked") }
            let app = folder.appending(path: "Peel.app", directoryHint: .isDirectory)
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(try ownRequirement() as CFString, [], &requirement) == errSecSuccess,
                  let requirement else { throw PeelError("this Peel's requirement could not be read") }
            try verify(app, build: release.build, bundleID: bundleID, requirement: requirement)
            return app
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Refuses `app` unless it is a folder (not a link) holding `bundleID`
    /// at `build`, whose signature, nested code included, satisfies
    /// `requirement` (`ownRequirement`).
    static func verify(_ app: URL, build: Int, bundleID: String, requirement: SecRequirement) throws {
        guard try fileType(at: app) == S_IFDIR else { throw PeelError("the update is not an app") }
        let info = Bundle(url: app)?.infoDictionary
        guard info?["CFBundleIdentifier"] as? String == bundleID else { throw PeelError("the update is not Peel") }
        guard (info?["CFBundleVersion"] as? String).flatMap(Int.init) == build else {
            throw PeelError("the update is not build \(build)")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw PeelError("the update's signature could not be read")
        }
        var error: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: SecCSFlags.RawValue(kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode))
        guard SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error) == errSecSuccess else {
            let reason = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "unknown"
            throw PeelError("the update is not signed as this Peel is: \(reason)")
        }
    }

    /// What an update must satisfy: this process's designated requirement
    /// (its bundle ID and the team that signed it), and notarized, so a
    /// signing key alone cannot make one.
    static func ownRequirement() throws -> String {
        var me: SecCode?
        var mine: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else {
            throw PeelError("this Peel's own signature could not be read")
        }
        return "(\(text as String)) and notarized"
    }

    /// Whether Peel can swap itself at `app` for a new build: a folder the
    /// person may write to, in one they may write to, not run from the disk
    /// image or where macOS moved it (App Translocation).
    public static func canReplace(_ app: URL) -> Bool {
        let fm = FileManager.default
        return !app.path.contains("/AppTranslocation/") && (try? fileType(at: app)) == S_IFDIR
            && fm.isWritableFile(atPath: app.path) && fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    /// Starts a shell that waits for process `pid` (this Peel) to quit,
    /// moves the app at `current` aside into a folder of its own, puts `new`
    /// in its place, checks it there against `requirement` (this Peel's,
    /// `ownRequirement`, when nil), and opens what is there with `opener`.
    /// If the new app cannot be moved in, or fails the check in place, the
    /// old one is put back: the person is never left without Peel.
    public static func replace(_ current: URL, with new: URL, after pid: Int32, requirement: String? = nil,
                               opener: String = "/usr/bin/open") throws {
        let requirement = try requirement ?? ownRequirement()
        let script = """
            while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
            aside="$(mktemp -d)" || { "$4" "$2"; exit 1; }
            if mv "$2" "$aside/Peel.app"; then
              if [ -d "$3" ] && [ ! -L "$3" ] && mv "$3" "$2" && [ ! -L "$2" ] \\
                && /usr/bin/codesign --verify --strict --deep -R "=$5" "$2" 2>/dev/null; then
                rm -rf "$aside"
              else
                rm -rf "$2"
                mv "$aside/Peel.app" "$2"
              fi
            fi
            "$4" "$2"
            """
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", script, "peel-update", String(pid), current.path, new.path, opener, requirement]
        shell.standardInput = FileHandle.nullDevice
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
    }
}
#endif
