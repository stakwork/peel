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
        asks = (requires?.object ?? [:]).filter { !["secrets", "optional"].contains($0.key) && $0.value != .bool(false) }
            .keys.map { TextLine.clean($0, max: 40) }.sorted()
        self.installed = installed.first { $0["package"]?.string == package }.map { here in
            Installed(version: here["version"]?.string, digest: here["digest"]?.string,
                      ref: here["source"]?["ref"]?.string, url: here["source"]?["url"]?.string,
                      replaceable: here["door"]?.string == "install" && here["source"]?["ref"]?.string != nil
                          && (here["items"]?.array ?? []).allSatisfy(Self.isUntouched))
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

    /// What is in `file`. Nothing is installed.
    public func readApp(_ file: Data) async throws -> AppPackage {
        let info: AgentKit.JSONValue
        do {
            info = try await upload(file, "packages/import")
        } catch let error as PeelError where error.description.contains("bad_package") {
            throw PeelError(String(localized: "That file is not an app, or it is damaged.", table: "Shared"))
        }
        let here = try await call("GET", "packages", what: "the apps")["packages"]?.array ?? []
        guard let app = AppPackage(info, installed: here) else { throw PeelError("strut's reply was unreadable.") }
        guard !app.needsOthers else { throw PeelError(String(localized: "This app needs other apps to be added with it. Peel can't add those from a file yet.", table: "Shared")) }
        return app
    }

    /// Installs `file`, which `readApp` read as `app`. strut takes no other
    /// version over one that is there: the old one is removed first, with what
    /// it saved, and put back when the new one fails.
    public func addApp(_ file: Data, _ app: AppPackage) async throws {
        guard !app.isHere else { return }
        if let old = app.installed {
            guard old.replaceable else {
                throw PeelError(String(localized: "The one here was changed or is kept up to date some other way, so it can't be replaced.", table: "Shared"))
            }
        }
        do {
            if app.installed != nil {
                let gone = try await call("DELETE", "packages/\(app.package)", what: "the app")
                // strut leaves a page that others hang under, and then takes no
                // other version. A data type always stays, and is no trouble.
                guard (gone["kept"]?.array ?? []).allSatisfy({ $0["kind"] == .string("type") }) else {
                    throw PeelError(String(localized: "Pages of the one here are still in use, so it can't be replaced.", table: "Shared"))
                }
            }
            try await follow(try await upload(file, "packages/import?install=true"))
        } catch {
            if let old = app.installed, let ref = old.ref {
                var body: [String: AgentKit.JSONValue] = ["ref": .string(ref), "wait": .bool(false)]
                if let digest = old.digest { body["digest"] = .string(digest) }
                if let url = old.url { body["url"] = .string(url) }
                do {
                    try await follow(try await call("POST", "packages/install", .object(body), what: "the app"))
                } catch let second {
                    throw PeelError(String(localized: "The new version failed, and the old one could not be put back: \(PeelError.readable(second)). Add the old file again.", table: "Shared"))
                }
            }
            throw error
        }
    }

    /// Waits for an install: its app is built as it goes in, seconds, more on a slow Mac.
    private func follow(_ started: AgentKit.JSONValue) async throws {
        guard let id = started["install"]?["id"]?.string else { throw PeelError("strut's reply was unreadable.") }
        for _ in 0..<480 {
            let install = try await call("GET", "packages/installs/\(id)", what: "the app")
            switch install["status"]?.string {
            case "done": return
            case "failed": throw PeelError(TextLine.clean(install["error"]?.string ?? "it failed", max: 300))
            default: try await Task.sleep(for: .milliseconds(500))
            }
        }
        throw PeelError(String(localized: "The app is still installing. Look in Apps in a minute.", table: "Shared"))
    }

    private func upload(_ file: Data, _ path: String) async throws -> AgentKit.JSONValue {
        guard let url = URL(string: path, relativeTo: server.base)?.absoluteURL else { throw PeelError("could not address strut") }
        let (status, data) = try await Web.requestStrut("POST", url, json: file, bearer: server.key,
                                                        headers: ["Content-Type": "application/zip"],
                                                        limit: MemoryServer.replyLimit, what: "the app", slow: true)
        return try Self.read(status, data)
    }
}
