import AgentKit
import Foundation
import PeelCore

/// An app in a file, a strut package's `.zip`, as Peel's strut reads it before
/// anything is installed (docs/add-app.md). Everything but the fingerprint is
/// the file's own word: a file is not signed, so nobody checked who made it.
public struct AppPackage: Equatable, Sendable {
    /// What is installed here under the same name.
    public struct Installed: Equatable, Sendable {
        public let version: String?
        public let digest: String?
        /// Where strut installed it from, to put it back.
        let ref: String?
        let url: String?
        /// A person added it, and nothing of it was changed here since.
        public let replaceable: Bool
        /// Nothing of it was changed here, however it came.
        let untouched: Bool
        /// Its pages, by name.
        let pages: [String]
    }

    /// `stakwork/lightning`.
    public let package: String
    public let version: String
    /// `sha256:<hex>` over its files: the same for the same app, whoever packed it.
    public let digest: String
    public let about: String?
    /// What it holds, by strut's kind (`app`, `workflow`, `step`, `concept`, `type`).
    public let holds: [String: Int]
    /// The secrets its steps can read.
    public let secrets: [String]
    /// The rest it asks strut for (`git`, `pay`), by strut's names.
    public let asks: [String]
    /// It brings other packages, which the person would not see here.
    let needsOthers: Bool
    public let installed: Installed?

    /// Who the file says made it: the first part of its name.
    public var maker: String { String(package.prefix { $0 != "/" }) }
    public var name: String { String(package.drop { $0 != "/" }.dropFirst()) }
    /// In groups of four, to compare by eye.
    public var fingerprint: String {
        let hex = Array(digest.replacing("sha256:", with: ""))
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<min($0 + 4, hex.count)]) }.joined(separator: " ")
    }
    public var isHere: Bool { installed != nil && installed?.digest == digest }

    init?(_ json: AgentKit.JSONValue, installed: [AgentKit.JSONValue]) {
        guard let package = json["package"]?.string, package.contains("/"),
              let version = json["version"]?.string, let digest = json["digest"]?.string else { return nil }
        self.package = TextLine.clean(package, max: 120)
        self.version = TextLine.clean(version, max: 40)
        self.digest = digest
        about = json["description"]?.string.map { TextLine.clean($0, max: 300) }
        holds = Dictionary((json["items"]?.array ?? []).compactMap { $0["kind"]?.string }.map { ($0, 1) }, uniquingKeysWith: +)
        let requires = json["requires"]
        needsOthers = requires?["packages"].map { $0.object?.isEmpty != true && $0.array?.isEmpty != true && $0 != .null } ?? false
        secrets = ["secrets", "optional"].flatMap { requires?[$0]?.array ?? [] }.compactMap(\.string).map { TextLine.clean($0, max: 80) }
        asks = (requires?.object ?? [:]).filter { !["secrets", "optional"].contains($0.key) && $0.value != .bool(false) && $0.value.array?.isEmpty != true }
            .keys.map { TextLine.clean($0, max: 40) }.sorted()
        self.installed = installed.first { $0["package"]?.string == package }.map { here in
            let untouched = (here["items"]?.array ?? []).allSatisfy(Self.isUntouched)
            return Installed(version: here["version"]?.string, digest: here["digest"]?.string,
                      ref: here["source"]?["ref"]?.string, url: here["source"]?["url"]?.string,
                      replaceable: here["door"]?.string == "install" && here["source"]?["ref"]?.string != nil && untouched,
                      untouched: untouched,
                      pages: (here["items"]?.array ?? []).filter { $0["kind"] == .string("concept") }.compactMap { $0["name"]?.string })
        }
    }

    /// strut can't always tell whether a page was edited, and then says nothing,
    /// and leaves the page when the app goes.
    private static func isUntouched(_ item: AgentKit.JSONValue) -> Bool {
        item["kind"] == .string("concept") ? item["modified"] == .bool(false) : item["modified"] != .bool(true)
    }
}

extension AutomationsClient {
    /// strut holds a package's zip to 64 MB.
    public static let appFileLimit = 64 << 20

    /// What is in `file`. Nothing is installed. `named`: the digest a server's
    /// code names, and then no other app is read from it.
    public func readApp(_ file: Data, named: String? = nil) async throws -> AppPackage {
        let info: AgentKit.JSONValue
        do {
            info = try await upload(file, "packages/import")
        } catch let error as PeelError where error.description.contains("bad_package") {
            throw PeelError(String(localized: "That file is not an app, or it is damaged.", table: "Shared"))
        }
        let here = try await call("GET", "packages", what: "the apps")["packages"]?.array ?? []
        guard let app = AppPackage(info, installed: here) else { throw PeelError("strut's reply was unreadable.") }
        guard named == nil || app.digest == named else {
            throw PeelError(String(localized: "Your server has another app than your code names. Ask for a new code.", table: "Shared"))
        }
        guard !app.needsOthers else { throw PeelError(String(localized: "This app needs other apps to be added with it. Peel can't add those yet.", table: "Shared")) }
        return app
    }

    /// Why an app whose `Installed` is not `replaceable` stays as it is.
    public static var keepsItsOwn: PeelError {
        PeelError(String(localized: "The one here was changed or is kept up to date some other way, so it can't be replaced.", table: "Shared"))
    }

    /// Throws why `app` can't take the place of the one that is there, if there is one.
    public func checkReplaceable(_ app: AppPackage, ours: Bool = false) async throws {
        guard let old = app.installed, !app.isHere else { return }
        guard ours ? old.untouched : old.replaceable else { throw Self.keepsItsOwn }
        guard try await !holdsOthers(under: old.pages) else {
            throw PeelError(String(localized: "You have pages of your own under this app's. Ask your assistant to move them, then try again.", table: "Shared"))
        }
    }

    /// Installs `file`, which `readApp` read as `app`. strut takes no other
    /// version over one that is there: the old one is removed first, with what
    /// it saved, and put back when the new one is not there in the end.
    /// `patience`: how long strut may say nothing. `ours`: a page Peel put
    /// there itself, for which strut keeps no word of how it came.
    public func addApp(_ file: Data, _ app: AppPackage, ours: Bool = false, patience: Duration = .seconds(30)) async throws {
        guard !app.isHere else { return }
        try await checkReplaceable(app, ours: ours)
        var held = false
        do {
            if app.installed != nil {
                let gone = try await call("DELETE", "packages/\(app.package)", what: "the app")
                // strut leaves a page that others hang under, and then takes no
                // other version. A data type always stays, and is no trouble.
                guard (gone["kept"]?.array ?? []).allSatisfy({ $0["kind"] == .string("type") }) else {
                    held = true
                    throw PeelError(String(localized: "Pages of the one here are still in use, so it can't be replaced.", table: "Shared"))
                }
            }
            try await install(app.package, app.digest, patience) { try await upload(file, "packages/import?install=true") }
        } catch let error where !(error is Unsure) {
            // Still there: strut did not remove it. But one held by its
            // pages has nothing else left.
            guard let old = app.installed, let ref = old.ref else { throw error }
            if !held { guard try await digest(of: app.package) == nil else { throw error } }
            var body: [String: AgentKit.JSONValue] = ["ref": .string(ref), "wait": .bool(false)]
            if let digest = old.digest { body["digest"] = .string(digest) }
            if let url = old.url { body["url"] = .string(url) }
            do {
                try await install(app.package, old.digest, patience) { try await call("POST", "packages/install", .object(body), what: "the app") }
            } catch let second where !(second is Unsure) {
                throw PeelError(String(localized: "The new version failed, and the old one could not be put back: \(PeelError.readable(second)). Add the old file again.", table: "Shared"))
            }
            throw error
        }
    }

    /// strut stopped answering, or is still at it: nobody knows yet how an
    /// install ended, so nothing may be put in its place.
    public struct Unsure: Error, CustomStringConvertible {
        public var description: String { String(localized: "The app is still installing. Look in Apps in a minute.", table: "Shared") }
    }

    /// Starts an install and waits for its end: its app is built as it goes in,
    /// seconds, more on a slow Mac. What strut then has is what counts, not
    /// whether each of its answers came.
    private func install(_ package: String, _ digest: String?, _ patience: Duration, start: () async throws -> AgentKit.JSONValue) async throws {
        var failure: any Error = PeelError("strut's reply was unreadable.")
        var id: String?
        do { id = try await start()["install"]?["id"]?.string } catch { failure = error }
        if let error = try await ended(id, patience)?["error"]?.string { failure = PeelError(TextLine.clean(error, max: 300)) }
        guard let here = try await self.digest(of: package), digest == nil || here == digest else { throw failure }
    }

    /// The install `id` once it ended, nil if strut no longer knows it. With
    /// no `id`, once none is under way: ours may be, though its answer was lost.
    private func ended(_ id: String?, _ patience: Duration) async throws -> AgentKit.JSONValue? {
        let clock = ContinuousClock(), start = clock.now
        var heard = start
        while true {
            if let installs = (try? await call("GET", "packages/installs", what: "the app"))?["installs"]?.array {
                heard = clock.now
                let mine = id.map { id in installs.filter { $0["id"]?.string == id } } ?? installs
                if !mine.contains(where: { ["queued", "running"].contains($0["status"]?.string) }) { return id == nil ? nil : mine.first }
            }
            guard clock.now - heard < patience, clock.now - start < .seconds(900) else { throw Unsure() }
            // Stopped while it installs: that is no answer either.
            do { try await Task.sleep(for: .milliseconds(500)) } catch { throw Unsure() }
        }
    }

    /// The digest of `package` as strut has it now, nil when it has none.
    private func digest(of package: String) async throws -> String? {
        guard let all = try? await call("GET", "packages?light=1", what: "the apps")["packages"]?.array else { throw Unsure() }
        return all.first { $0["package"]?.string == package }.map { $0["digest"]?.string ?? "" }
    }

    private func upload(_ file: Data, _ path: String) async throws -> AgentKit.JSONValue {
        guard let url = URL(string: path, relativeTo: server.base)?.absoluteURL else { throw PeelError("could not address strut") }
        let (status, data) = try await Web.requestStrut("POST", url, json: file, bearer: server.key,
                                                        headers: ["Content-Type": "application/zip"],
                                                        limit: MemoryServer.replyLimit, what: "the app", slow: true)
        return try Self.read(status, data)
    }
}
