import Foundation

/// Why Peel won't approve a server's request, in the person's words. Each
/// refusal is its own case, so a test names the one it means.
public enum RunProblem: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    /// The store answered with a status, or not at all (nil).
    case storeFailed(Int?)
    /// No such request in the store.
    case noRequest
    /// Something in the store does not read as its format.
    case unreadable
    /// The request's own time ran out before it was approved.
    case ranOut
    /// The same, for one that was approved and may have reached the server.
    case ranOutUnconfirmed
    /// The action in the store is not the one that was asked for.
    case actionChanged
    /// The action is signed for another server.
    case actionForOtherServer
    /// The action's signature, or the permission behind it, does not hold.
    case actionNotTrusted
    /// The permission behind the action ran out.
    case actionExpired
    /// A value is missing, extra or outside its limits, by its label.
    case badValue(String)
    /// The invoice cannot be read, names no amount, or ran out.
    case badInvoice
    /// The server's code gave no permission, or there is no server.
    case noPermission
    /// The permission is not signed by the organization, or not for this key.
    case permissionNotTrusted
    case permissionForOtherKey
    case permissionExpired
    case permissionForOtherServer
    /// The permission only lets its holder look.
    case onlyLook
    case actionNotAllowed
    /// Over what the permission lets one request move.
    case tooMuch
    /// Approved from this Peel before.
    case alreadyApproved
    /// Touch ID or the passcode was cancelled or refused: nothing signed.
    case notConfirmed
    case noKey

    public var description: String {
        switch self {
        case .storeFailed(401), .storeFailed(403):
            String(localized: "The server's store no longer takes Peel's token. Get a new code.", table: "Shared")
        case .storeFailed: String(localized: "The server's store didn't answer. Try again.", table: "Shared")
        case .noRequest: String(localized: "This request is no longer there.", table: "Shared")
        case .unreadable: String(localized: "Peel can't read this request.", table: "Shared")
        case .ranOut: String(localized: "This request ran out. Ask for it again.", table: "Shared")
        case .ranOutUnconfirmed: String(localized: "This request ran out. It may have been done: check before you ask again.", table: "Shared")
        case .actionChanged: String(localized: "This action changed after it was asked for. Ask for it again.", table: "Shared")
        case .actionForOtherServer: String(localized: "This action is for another server.", table: "Shared")
        case .actionNotTrusted: String(localized: "This action isn't signed by anyone you trust.", table: "Shared")
        case .actionExpired: String(localized: "This action's signature ran out. It has to be signed again.", table: "Shared")
        case .badValue(let label): String(localized: "“\(label)” is outside what this action allows.", table: "Shared")
        case .badInvoice: String(localized: "This invoice can't be paid: it ran out, has no amount or can't be read.", table: "Shared")
        case .noPermission: String(localized: "You can't approve anything here yet. Ask for a new code.", table: "Shared")
        case .permissionNotTrusted: String(localized: "Your permission isn't signed by this organization.", table: "Shared")
        case .permissionForOtherKey: String(localized: "This permission is for another key.", table: "Shared")
        case .permissionExpired: String(localized: "Your permission ran out.", table: "Shared")
        case .permissionForOtherServer: String(localized: "Your permission doesn't cover this server.", table: "Shared")
        case .onlyLook: String(localized: "Your permission only lets you look.", table: "Shared")
        case .actionNotAllowed: String(localized: "Your permission doesn't cover this action.", table: "Shared")
        case .tooMuch: String(localized: "This is more than your permission lets one request move.", table: "Shared")
        case .alreadyApproved: String(localized: "You already approved this request.", table: "Shared")
        case .notConfirmed: String(localized: "Not approved.", table: "Shared")
        case .noKey: String(localized: "This Mac's approval key is gone. Get a new code.", table: "Shared")
        }
    }

    public var errorDescription: String? { description }
}
