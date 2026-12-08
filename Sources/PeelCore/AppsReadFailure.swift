import Foundation

/// Why a strut's apps could not be read (a linked Stadeum server's,
/// `Boxes.readApps`): the HTTP status it answered with, or nil when it
/// never did (offline, timed out).
public struct AppsReadFailure: Error, Equatable, Sendable, CustomStringConvertible {
    public let status: Int?

    public init(status: Int?) { self.status = status }

    /// The failure `error` is: a refusal that carried its status, else a transient one.
    public init(_ error: any Error) {
        self = (error as? AppsReadFailure) ?? AppsReadFailure(status: nil)
    }

    /// The server no longer lets this person in, or no longer has the app
    /// list (401, 403, 404): what was listed for it goes. Anything else
    /// (a timeout, a 5xx, no network) may pass, so what it listed stays.
    public var lostAccess: Bool {
        guard let status else { return false }
        return status == 401 || status == 403 || status == 404
    }

    public var description: String { status.map { "HTTP \($0)" } ?? "no answer" }
}
