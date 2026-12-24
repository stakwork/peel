import Foundation
import Observation
import PeelCore

/// Coordinates `peel://stadeum/signin` across iOS and macOS: validates the offer,
/// asks the person to confirm signing in to `<host>`, signs the challenge with
/// the account's root key, posts to `/api/signin/peel/verify`, and surfaces
/// success or Stadeum's returned error message without saving a linked box.
///
/// A link that names a person asks to link Peel to them, and the server may
/// name its box to link next (docs/box-link.md, "One yes for two servers"):
/// that yes covers a box at the same host or under it (`link`); any other is
/// asked about on its own (`ask`).
@MainActor @Observable
public final class StadeumSignInController {
    public enum Result: Equatable, Sendable {
        case signedIn(host: String)
        case linked(host: String)
        case failed(host: String?, message: String, linking: Bool = false)
    }

    /// A sign-in offer waiting for the person's explicit approval.
    public private(set) var asking: StadeumSignInOffer?
    /// The offer currently being signed and verified.
    public private(set) var signing: StadeumSignInOffer?
    /// Outcome of the last attempt (or pre-flight validation error).
    public private(set) var result: Result?

    /// Signs a `VisitorChallenge` with the open account's root key (`Engine.signStadeumSignIn`).
    @ObservationIgnored public var sign: (@Sendable (VisitorChallenge) async throws -> VisitorSignature)?
    /// The open account's alias, if set.
    @ObservationIgnored public var accountName: (@MainActor () -> String?)?
    /// Whether loopback `http://` URLs are allowed (development profiles only).
    @ObservationIgnored public var allowsLoopback: (@MainActor () -> Bool)?
    /// Links to a box this yes covers, and answers why it couldn't, in words (`Boxes.link`).
    @ObservationIgnored public var link: (@MainActor (BoxLinkOffer) async -> String?)?
    /// Asks about a box this yes doesn't cover (`Boxes.take`).
    @ObservationIgnored public var ask: (@MainActor (BoxLinkOffer) -> Void)?
    /// The box to ask about once the outcome is dismissed.
    @ObservationIgnored private var next: BoxLinkOffer?
    @ObservationIgnored private var generation = 0

    public init() {}

    /// True whenever the confirmation sheet or outcome sheet should be shown.
    public var isPresented: Bool {
        asking != nil || signing != nil || result != nil
    }

    /// Presents a `peel://stadeum/signin` offer for confirmation, or shows why Peel won't sign it.
    public func take(_ offer: StadeumSignInOffer) {
        result = nil
        next = nil
        // Before an account is unlocked, defer loopback policy check until approval.
        let loopback = allowsLoopback?() ?? true
        if let refusal = offer.problem(allowsLoopback: loopback) {
            asking = nil
            result = .failed(host: offer.host, message: refusal, linking: offer.person != nil)
            return
        }
        asking = offer
    }

    /// Reports a malformed `peel://stadeum/signin` link.
    public func takeInvalidLink() {
        asking = nil
        result = .failed(
            host: nil,
            message: String(localized: "That Stadeum sign-in link is invalid or incomplete. Request a new one from Stadeum.", table: "Shared")
        )
    }

    /// Cancels the pending confirmation without signing anything.
    public func decline() {
        asking = nil
    }

    /// Dismisses the success or error feedback.
    public func dismissResult() {
        result = nil
    }

    /// Dismisses whichever non-busy state is currently shown.
    public func dismiss() {
        if signing != nil { return }
        asking = nil
        result = nil
    }

    /// The outcome is off the screen: asks about the box it named that the yes didn't cover.
    public func askNext() {
        guard !isPresented, let offer = next else { return }
        next = nil
        ask?(offer)
    }

    /// Account closed: drop in-flight sign-in work, keep any pending `asking` offer for unlock.
    public func close() {
        generation += 1
        signing = nil
        result = nil
        next = nil
    }

    /// Approves the pending sign-in: signs the challenge with the root key and posts to Stadeum.
    @discardableResult
    public func accept() -> Task<Void, Never>? {
        guard let offer = asking else { return nil }
        asking = nil
        let linking = offer.person != nil
        if let busy = signing {
            result = .failed(
                host: offer.host,
                message: String(localized: "Peel is still signing in to \(busy.host). Try again once it finishes.", table: "Shared"),
                linking: linking
            )
            return nil
        }
        guard let sign else {
            result = .failed(
                host: offer.host,
                message: linking
                    ? String(localized: "Unlock Peel to link it to \(offer.host).", table: "Shared")
                    : String(localized: "Unlock Peel to sign in to \(offer.host).", table: "Shared"),
                linking: linking
            )
            return nil
        }
        let loopback = allowsLoopback?() ?? false
        if let refusal = offer.problem(allowsLoopback: loopback) {
            result = .failed(host: offer.host, message: refusal, linking: linking)
            return nil
        }
        let generation = generation
        signing = offer
        result = nil
        let name = accountName?()
        return Task {
            defer { if generation == self.generation { signing = nil } }
            do {
                let signed = try await sign(offer.challenge)
                let next = try await StadeumSignInClient(server: offer.server).verify(offer.challenge, signed: signed, name: name)
                guard generation == self.generation else { return }
                if let next, linking, next.isCovered(by: offer.host) {
                    let problem = await link?(next)
                    guard generation == self.generation else { return }
                    if let problem {
                        result = .failed(host: next.host, message: problem, linking: true)
                        return
                    }
                } else {
                    self.next = next
                }
                result = linking ? .linked(host: offer.host) : .signedIn(host: offer.host)
            } catch let error as PeelError {
                guard generation == self.generation else { return }
                result = .failed(host: offer.host, message: error.description, linking: linking)
            } catch {
                guard generation == self.generation else { return }
                result = .failed(
                    host: offer.host,
                    message: PeelError.noted(error, couldNot: linking
                        ? String(localized: "link Peel to \(offer.host)", table: "Shared")
                        : String(localized: "sign in to \(offer.host)", table: "Shared")),
                    linking: linking
                )
            }
        }
    }
}

/// What the iPhone's sheet and the Mac's card say of the link, which signs
/// in or, naming a person, links Peel to them.
extension StadeumSignInOffer {
    public var question: String {
        guard let person else { return String(localized: "Sign in to \(host)?", table: "Shared") }
        return String(localized: "Link Peel to \(host) as \(person)?", table: "Shared")
    }

    public var detail: String {
        person == nil
            ? String(localized: "Approve signing in to \(host) with your Peel account.", table: "Shared")
            : String(localized: "Link only if you just asked for this there.", table: "Shared")
    }

    public var yes: String {
        person == nil ? String(localized: "Sign in", table: "Shared") : String(localized: "Link", table: "Shared")
    }

    public var progress: String {
        person == nil
            ? String(localized: "Signing in to \(host)…", table: "Shared")
            : String(localized: "Linking to \(host)…", table: "Shared")
    }
}

extension StadeumSignInController.Result {
    public var succeeded: Bool {
        if case .failed = self { return false }
        return true
    }

    public var title: String {
        switch self {
        case .signedIn(let host): String(localized: "Signed in to \(host)", table: "Shared")
        case .linked(let host): String(localized: "Linked to \(host)", table: "Shared")
        case .failed(_, _, linking: false): String(localized: "Sign-in failed", table: "Shared")
        case .failed(_, _, linking: true): String(localized: "Couldn't link Peel", table: "Shared")
        }
    }

    public var detail: String {
        guard case .failed(_, let message, _) = self else {
            return String(localized: "You can return to your browser.", table: "Shared")
        }
        return message
    }
}
