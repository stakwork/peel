import Foundation

// BoxLink-authenticated client for Stadeum's `stadeum/alerts/*` workflows:
// - `stadeum/alerts/pull`          (pull alerts with seq > since)
// - `stadeum/alerts/respond`       (submit AlertResponse & trigger broadcaster)
// - `stadeum/alerts/set-status`    (advertise MemberStatus, actor derived from token)
// - `stadeum/alerts/register-push` (register/unregister PushDevice wake target)

/// Errors specific to calling Stadeum's alert workflows over a `BoxLink`.
public enum BoxAlertsError: LocalizedError, Sendable, Equatable {
    /// The Stadeum box does not have `stadeum/alerts` installed (HTTP 404).
    case unsupported(boxTitle: String)
    /// The workflow run failed on the Stadeum box.
    case workflowFailed(boxTitle: String, workflow: String, message: String)
    /// The workflow run did not settle within the polling timeout.
    case timedOut(boxTitle: String, workflow: String)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let boxTitle):
            return "\(boxTitle) does not have stadeum/alerts installed."
        case .workflowFailed(let boxTitle, let workflow, let message):
            return "\(boxTitle) failed running \(workflow): \(message)"
        case .timedOut(let boxTitle, let workflow):
            return "\(boxTitle) timed out running \(workflow)."
        }
    }
}

/// Transport abstraction for calling `stadeum/alerts/*` on a linked Stadeum box.
public protocol BoxAlertsTransport: Sendable {
    func pullAlerts(
        _ link: BoxLink,
        since: Int,
        limit: Int,
        recordDelivery: Bool
    ) async throws -> AlertPullResult

    @discardableResult
    func respondToAlert(
        _ link: BoxLink,
        payload: AlertResponsePayload
    ) async throws -> String

    @discardableResult
    func setMemberStatus(
        _ link: BoxLink,
        state: UserAvailability,
        note: String?,
        until: Date?,
        sourceDevice: String?
    ) async throws -> MemberStatusResponse

    @discardableResult
    func registerPushDevice(
        _ link: BoxLink,
        token: String,
        platform: String,
        topic: String,
        unregister: Bool
    ) async throws -> PushWakeRegistrationResponse
}

/// Live `BoxAlertsTransport` backed by `BoxClient` and `BoxLink.token`.
public struct BoxAlertsClient: BoxAlertsTransport {
    public static let pullWorkflow = "stadeum/alerts/pull"
    public static let respondWorkflow = "stadeum/alerts/respond"
    public static let setStatusWorkflow = "stadeum/alerts/set-status"
    public static let registerPushWorkflow = "stadeum/alerts/register-push"

    public let pollTimeout: Duration
    public let pollInterval: Duration

    public init(pollTimeout: Duration = .seconds(30), pollInterval: Duration = .milliseconds(350)) {
        self.pollTimeout = pollTimeout
        self.pollInterval = pollInterval
    }

    public func pullAlerts(
        _ link: BoxLink,
        since: Int,
        limit: Int = 50,
        recordDelivery: Bool = true
    ) async throws -> AlertPullResult {
        try await BoxClient(box: link.url).pullAlerts(
            link, since: since, limit: limit, recordDelivery: recordDelivery,
            pollTimeout: pollTimeout, pollInterval: pollInterval
        )
    }

    @discardableResult
    public func respondToAlert(
        _ link: BoxLink,
        payload: AlertResponsePayload
    ) async throws -> String {
        try await BoxClient(box: link.url).respondToAlert(
            link, payload: payload,
            pollTimeout: pollTimeout, pollInterval: pollInterval
        )
    }

    @discardableResult
    public func setMemberStatus(
        _ link: BoxLink,
        state: UserAvailability,
        note: String?,
        until: Date?,
        sourceDevice: String?
    ) async throws -> MemberStatusResponse {
        try await BoxClient(box: link.url).setMemberStatus(
            link, state: state, note: note, until: until, sourceDevice: sourceDevice,
            pollTimeout: pollTimeout, pollInterval: pollInterval
        )
    }

    @discardableResult
    public func registerPushDevice(
        _ link: BoxLink,
        token: String,
        platform: String = "ios",
        topic: String = "com.sphinx.peel",
        unregister: Bool = false
    ) async throws -> PushWakeRegistrationResponse {
        try await BoxClient(box: link.url).registerPushDevice(
            link, token: token, platform: platform, topic: topic, unregister: unregister,
            pollTimeout: pollTimeout, pollInterval: pollInterval
        )
    }
}

extension BoxClient {
    /// Max response payload when pulling alerts (2 MB).
    static let alertsReplyLimit = 2 * 1024 * 1024

    /// Pulls alerts with `seq > since` from `stadeum/alerts/pull` using `link.token`.
    public func pullAlerts(
        _ link: BoxLink,
        since: Int,
        limit: Int = 50,
        recordDelivery: Bool = true,
        pollTimeout: Duration = .seconds(30),
        pollInterval: Duration = .milliseconds(350)
    ) async throws -> AlertPullResult {
        let clampedLimit = max(1, min(500, limit))
        let input: [String: JSONValue] = [
            "since": .int(Int64(max(0, since))),
            "limit": .int(Int64(clampedLimit)),
            "record_delivery": .bool(recordDelivery),
        ]
        let output = try await runAlertWorkflow(
            BoxAlertsClient.pullWorkflow,
            input: .object(input),
            as: link,
            pollTimeout: pollTimeout,
            pollInterval: pollInterval
        )
        return try Self.decodeAlertOutput(AlertPullResult.self, from: output, boxTitle: title, workflow: BoxAlertsClient.pullWorkflow)
    }

    /// Posts an `AlertResponse` to `stadeum/alerts/respond` (which also triggers the broadcaster).
    /// Returns the updated `alert_state` string.
    @discardableResult
    public func respondToAlert(
        _ link: BoxLink,
        payload: AlertResponsePayload,
        pollTimeout: Duration = .seconds(30),
        pollInterval: Duration = .milliseconds(350)
    ) async throws -> String {
        var input: [String: JSONValue] = [
            "alert_id": .string(payload.alertId),
            "verdict": .string(payload.verdict.rawValue),
            "by": .string(payload.by.rawValue),
        ]
        if let reason = payload.reason, !reason.isEmpty {
            input["reason"] = .string(String(reason.prefix(2000)))
        }
        if let deferUntil = payload.deferUntil, !deferUntil.isEmpty {
            input["defer_until"] = .string(deferUntil)
        }
        let output = try await runAlertWorkflow(
            BoxAlertsClient.respondWorkflow,
            input: .object(input),
            as: link,
            pollTimeout: pollTimeout,
            pollInterval: pollInterval
        )
        if case .object(let dict) = output, let state = dict["alert_state"]?.string {
            return state
        }
        return "open"
    }

    /// Advertises the user's availability to `stadeum/alerts/set-status`.
    /// Actor is always derived from `link.token` on Stadeum.
    @discardableResult
    public func setMemberStatus(
        _ link: BoxLink,
        state: UserAvailability,
        note: String?,
        until: Date?,
        sourceDevice: String?,
        pollTimeout: Duration = .seconds(30),
        pollInterval: Duration = .milliseconds(350)
    ) async throws -> MemberStatusResponse {
        var input: [String: JSONValue] = [
            "state": .string(state.rawValue),
        ]
        if let note, !note.isEmpty {
            input["note"] = .string(String(note.prefix(500)))
        }
        if let until {
            input["until"] = .string(Self.iso8601String(until))
        }
        if let sourceDevice, !sourceDevice.isEmpty {
            input["source_device"] = .string(String(sourceDevice.prefix(128)))
        }
        let output = try await runAlertWorkflow(
            BoxAlertsClient.setStatusWorkflow,
            input: .object(input),
            as: link,
            pollTimeout: pollTimeout,
            pollInterval: pollInterval
        )
        return try Self.decodeAlertOutput(MemberStatusResponse.self, from: output, boxTitle: title, workflow: BoxAlertsClient.setStatusWorkflow)
    }

    /// Registers or unregisters this device's push-wake target via `stadeum/alerts/register-push`.
    /// Actor is always derived from `link.token` on Stadeum.
    @discardableResult
    public func registerPushDevice(
        _ link: BoxLink,
        token: String,
        platform: String = "ios",
        topic: String = "com.sphinx.peel",
        unregister: Bool = false,
        pollTimeout: Duration = .seconds(30),
        pollInterval: Duration = .milliseconds(350)
    ) async throws -> PushWakeRegistrationResponse {
        let input: [String: JSONValue] = [
            "token": .string(token),
            "platform": .string(platform),
            "topic": .string(topic),
            "unregister": .bool(unregister),
        ]
        let output = try await runAlertWorkflow(
            BoxAlertsClient.registerPushWorkflow,
            input: .object(input),
            as: link,
            pollTimeout: pollTimeout,
            pollInterval: pollInterval
        )
        return try Self.decodeAlertOutput(
            PushWakeRegistrationResponse.self,
            from: output,
            boxTitle: title,
            workflow: BoxAlertsClient.registerPushWorkflow
        )
    }

    // MARK: - Strut workflow execution helper

    private func runAlertWorkflow(
        _ workflow: String,
        input: JSONValue,
        as link: BoxLink,
        pollTimeout: Duration,
        pollInterval: Duration
    ) async throws -> JSONValue {
        let escapedWorkflow = Self.escapedWorkflowPath(workflow)
        let body = try JSONEncoder.strut.encode(JSONValue.object(["input": input]))
        let runURL = box.appending(path: "workflows/\(escapedWorkflow)/run")
        let (status, data) = try await Web.requestStrut(
            "POST", runURL, json: body, bearer: link.token,
            limit: Self.alertsReplyLimit, what: title, timeout: 30
        )
        if status == 401 { throw TokenRefused() }
        if status == 404 { throw BoxAlertsError.unsupported(boxTitle: title) }
        if status == 429 { throw busy }
        guard (200..<300).contains(status) else {
            throw BoxAlertsError.workflowFailed(
                boxTitle: title, workflow: workflow,
                message: Self.said(data) ?? "HTTP \(status)"
            )
        }
        guard case .object(let initial)? = JSON.decode(JSONValue.self, from: String(decoding: data, as: UTF8.self)) else {
            throw BoxAlertsError.workflowFailed(boxTitle: title, workflow: workflow, message: "Unreadable JSON response.")
        }

        // If Strut answered synchronously with output, return immediately.
        if initial["status"]?.string == "success", let output = initial["output"] {
            return output
        }
        if let runStatus = initial["status"]?.string, ["error", "failed", "cancelled"].contains(runStatus) {
            let msg = Self.extractErrorMessage(from: initial["error"]) ?? "Run \(runStatus)"
            throw BoxAlertsError.workflowFailed(boxTitle: title, workflow: workflow, message: TextLine.clean(msg, max: 200))
        }

        // Asynchronous run: poll `GET workflows/<workflow>/runs/<runId>`.
        guard let runId = initial["runId"]?.string,
              runId.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$"#, options: .regularExpression) != nil else {
            if let output = initial["output"] { return output }
            throw BoxAlertsError.workflowFailed(boxTitle: title, workflow: workflow, message: "Missing runId in response.")
        }

        let pollURL = box.appending(path: "workflows/\(escapedWorkflow)/runs/\(runId)")
        let deadline = ContinuousClock.now + pollTimeout
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: pollInterval)
            let (pollStatus, pollData) = try await Web.requestStrut(
                "GET", pollURL, json: nil, bearer: link.token,
                limit: Self.alertsReplyLimit, what: title, timeout: 15
            )
            if pollStatus == 401 { throw TokenRefused() }
            if pollStatus == 429 { continue }
            guard (200..<300).contains(pollStatus),
                  case .object(let summary)? = JSON.decode(JSONValue.self, from: String(decoding: pollData, as: UTF8.self)) else {
                continue
            }
            switch summary["status"]?.string {
            case "success":
                return summary["output"] ?? .object([:])
            case "error", "failed", "cancelled":
                let msg = Self.extractErrorMessage(from: summary["error"]) ?? "Run failed"
                throw BoxAlertsError.workflowFailed(boxTitle: title, workflow: workflow, message: TextLine.clean(msg, max: 200))
            default:
                continue
            }
        }
        throw BoxAlertsError.timedOut(boxTitle: title, workflow: workflow)
    }

    private static func extractErrorMessage(from value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let message): return message
        case .object(let dict): return dict["message"]?.string
        default: return nil
        }
    }

    static func escapedWorkflowPath(_ name: String) -> String {
        name.split(separator: "/").map { segment in
            String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
        }.joined(separator: "/")
    }

    static func decodeAlertOutput<T: Decodable>(
        _ type: T.Type,
        from value: JSONValue,
        boxTitle: String,
        workflow: String
    ) throws -> T {
        let data = try JSONEncoder.strut.encode(value)
        do {
            return try JSONDecoder.strut.decode(T.self, from: data)
        } catch {
            throw BoxAlertsError.workflowFailed(
                boxTitle: boxTitle, workflow: workflow,
                message: "Unexpected output shape: \(error.localizedDescription)"
            )
        }
    }

    static func iso8601String(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}
