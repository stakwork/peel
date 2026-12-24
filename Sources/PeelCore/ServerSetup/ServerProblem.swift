import Foundation

/// Why Peel won't set a server up, or change who may use it, in the person's words.
public enum ServerProblem: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
    /// The app brings nothing to set a server up with, or something Peel can't read.
    case noFile, badFile
    case badAddress
    /// The code is for this address, not the one that was typed.
    case otherAddress(String)
    /// It says what may be approved, which a server's own never does.
    case notItsCode
    /// No answer through the tunnel: the port, or the address. Which one can't be told.
    case noAnswer(ServerPlace)
    /// It takes this Mac's code no more.
    case refused
    /// It answered, and could not do it.
    case failed
    /// It answers, and has nothing to approve yet.
    case notReady
    /// What it sent is not from the server the code is for, or not readable.
    case notTrusted
    /// It obeys someone else's key.
    case otherOwner
    /// It asks for another thing than the app's file says.
    case otherThanTheApp
    /// Too big to be taken by any server.
    case tooBig
    /// The approval ran out: Renew first.
    case ended
    case notASetup
    // A person
    case badKey, keyTaken, badName, nameTaken, ownName, full

    public var description: String {
        switch self {
        case .noFile: String(localized: "This app doesn't set up a server.", table: "Shared")
        case .badFile: String(localized: "Peel can't read how this app sets up a server.", table: "Shared")
        case .badAddress: String(localized: "Type an address like example.com or 203.0.113.5.", table: "Shared")
        case .otherAddress(let place):
            String(localized: "This code is for \(place), not for the address you typed.", table: "Shared")
        case .notItsCode: String(localized: "This isn't the code your line ended with. Copy that one.", table: "Shared")
        case .noAnswer(let place):
            String(localized: "No answer. Check two things: UDP port \(String(place.port)) is open to everyone, and \(place.host) is your server.", table: "Shared")
        case .refused: String(localized: "Your server no longer takes this Mac's code. Paste your line on it again.", table: "Shared")
        case .failed: String(localized: "Your server couldn't do that. Try again.", table: "Shared")
        case .notReady: String(localized: "Your server isn't ready yet. Try again in a minute.", table: "Shared")
        case .notTrusted: String(localized: "This answer isn't from your server. Nothing was approved.", table: "Shared")
        case .otherOwner: String(localized: "This server was set up for someone else. Paste your line on it again. Nothing was approved.", table: "Shared")
        case .otherThanTheApp: String(localized: "The server asks for something else than its app says. Nothing was approved.", table: "Shared")
        case .tooBig: String(localized: "This is too much for a server to take.", table: "Shared")
        case .ended: String(localized: "Renew first.", table: "Shared")
        case .notASetup: String(localized: "This server wasn't set up on this Mac.", table: "Shared")
        case .badKey: String(localized: "That is not a key from another Mac. Copy all of it again.", table: "Shared")
        case .keyTaken: String(localized: "That Mac is already on the list.", table: "Shared")
        case .badName: String(localized: "Type a name.", table: "Shared")
        case .nameTaken: String(localized: "That name is already on the list.", table: "Shared")
        case .ownName: String(localized: "This Mac has that name. Type another.", table: "Shared")
        case .full: String(localized: "The list is full.", table: "Shared")
        }
    }

    public var errorDescription: String? { description }
}
