import Foundation
import Observation
import PeelCore

/// Coordinates `peel://stadeum/signin` across iOS and macOS: validates the offer,
/// asks the person to confirm signing in to `<host>`, signs the challenge with
/// the account's root key, posts to `/api/signin/peel/verify`, and surfaces
/// success or Stadeum's returned error message without saving a linked box.
@MainActor @Observable
public final class StadeumSignInController {
    public enum Result: Equatable, Sendable {
        case signedIn(host: String)
        case failed(host: String?, message: String)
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
    @ObservationIgnored private var generation = 0

    public init() {}

    /// True whenever the confirmation sheet or outcome sheet should be shown.
    public var isPresented: Bool {
        asking != nil || signing != nil || result != nil
    }

    /// Presents a `peel://stadeum/signin` offer for confirmation, or shows why Peel won't sign it.
    public func take(_ offer: StadeumSignInOffer) {
        result = nil
        // Before an account is unlocked, defer loopback policy check until approval.
        let loopback = allowsLoopback?() ?? true
        if let refusal = offer.problem(allowsLoopback: loopback) {
            asking = nil
            result = .failed(host: offer.host, message: refusal)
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

    /// Account closed: drop in-flight sign-in work, keep any pending `asking` offer for unlock.
    public func close() {
        generation += 1
        signing = nil
        result = nil
    }

    /// Approves the pending sign-in: signs the challenge with the root key and posts to Stadeum.
    @discardableResult
    public func accept() -> Task<Void, Never>? {
        guard let offer = asking else { return nil }
        asking = nil
        if let busy = signing {
            result = .failed(
                host: offer.host,
                message: String(localized: "Peel is still signing in to \(busy.host). Try again once it finishes.", table: "Shared")
            )
            return nil
        }
        guard let sign else {
            result = .failed(
                host: offer.host,
                message: String(localized: "Unlock Peel to sign in to \(offer.host).", table: "Shared")
            )
            return nil
        }
        let loopback = allowsLoopback?() ?? false
        if let refusal = offer.problem(allowsLoopback: loopback) {
            result = .failed(host: offer.host, message: refusal)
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
                try await StadeumSignInClient(server: offer.server).verify(offer.challenge, signed: signed, name: name)
                guard generation == self.generation else { return }
                result = .signedIn(host: offer.host)
            } catch let error as PeelError {
                guard generation == self.generation else { return }
                result = .failed(host: offer.host, message: error.description)
            } catch {
                guard generation == self.generation else { return }
                result = .failed(
                    host: offer.host,
                    message: PeelError.noted(error, couldNot: String(localized: "sign in to \(offer.host)", table: "Shared"))
                )
            }
        }
    }
}
