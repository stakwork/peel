import Foundation

/// This phone as Apple knows it: what a server needs to show a notification on it.
public struct BoxPhone: Codable, Equatable, Sendable {
    public let token: String
    /// The app's bundle ID, which a push is addressed to.
    public let appID: String
    /// Whether the token is for Apple's sandbox (a Debug build).
    public let sandbox: Bool

    public init(token: String, appID: String, sandbox: Bool) {
        self.token = token
        self.appID = appID
        self.sandbox = sandbox
    }
}

/// Notifications from a server (docs/box-notifications.md), sent by the
/// `stadeum/notifications` package installed there: what each person is told
/// about is theirs to choose in its Alerts app.
extension BoxClient {
    /// The app that says a server sends notifications.
    public static let alertsApp = "stadeum/notifications/alerts"
    static let phoneWorkflow = "stadeum/notifications/phone"

    /// The box said no: it has changed nothing. After any other failure it may
    /// have the phone all the same.
    public struct NotificationsRefused: Error {
        public let why: PeelError
    }

    /// Turns the box's notifications to `person` on or off for `phone`, and
    /// waits until the box has it: a switch that says on is on.
    public func setNotifications(
        _ on: Bool, for phone: BoxPhone, as person: BoxLink,
        every: Duration = .milliseconds(400), within: Duration = .seconds(30)
    ) async throws {
        let input: [String: JSONValue] = ["token": .string(phone.token), "on": .bool(on), "app": .string(phone.appID), "sandbox": .bool(phone.sandbox)]
        // One component, so the slashes in the name are escaped.
        let workflow = box.appending(path: "workflows").appending(component: Self.phoneWorkflow)
        let (status, data) = try await asPerson("POST", workflow.appending(path: "run"), person, JSONEncoder.strut.encode(["input": input]))
        if status == 404 {
            // Without the package it notifies nobody.
            guard on else { return }
            throw NotificationsRefused(why: PeelError(String(localized: "\(title) doesn't send notifications.", table: "Shared")))
        }
        if status == 429 { throw NotificationsRefused(why: busy) }
        if (400..<500).contains(status) { throw NotificationsRefused(why: notificationsFailure(Self.said(data) ?? "HTTP \(status)")) }
        guard (200..<300).contains(status), let run = Self.fields(data)["runId"]?.string, run.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }), !run.isEmpty else {
            throw notificationsFailure(Self.said(data) ?? "HTTP \(status)")
        }
        let deadline = ContinuousClock.now + within
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: every)
            // A run just begun may not be there yet.
            let (status, data) = try await asPerson("GET", workflow.appending(path: "runs/\(run)"), person, nil)
            guard status == 200 else { continue }
            switch Self.fields(data)["status"]?.string {
            case "success": return
            case "error", "cancelled": throw NotificationsRefused(why: notificationsFailure(nil))
            default: continue
            }
        }
        throw notificationsFailure(nil)
    }

    private static func fields(_ data: Data) -> [String: JSONValue] {
        guard case .object(let fields)? = JSON.decode(JSONValue.self, from: String(decoding: data, as: UTF8.self)) else { return [:] }
        return fields
    }

    private func notificationsFailure(_ said: String?) -> PeelError {
        let failed = String(localized: "\(title) could not change its notifications.", table: "Shared")
        return PeelError(said.map { "\(failed) \($0)" } ?? failed)
    }
}
