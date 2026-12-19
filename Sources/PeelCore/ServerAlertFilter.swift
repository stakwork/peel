import Foundation

// Local Stadeum server alert filtering (work item `local-filter`):
// - `Personal` -> `Server Alerts` -> `<server> alerts` Concept naming & markdown formatting
// - Protocol seams (`ServerAlertRuleStore`, `ServerAlertClassifier`, `ServerAlertEvaluator`)
// - `LocalServerAlertEvaluator` combining fast deterministic overrides, learned feedback,
//   optional LLM classification for plain-English rules, and safe offline fallback.

/// One Concept page under `Personal` -> `Server Alerts` in the user's graph DB.
public struct ServerAlertConceptPage: Sendable, Equatable {
    public var refID: String
    public var name: String
    public var description: String?
    public var docs: String

    public init(refID: String, name: String, description: String? = nil, docs: String) {
        self.refID = refID
        self.name = name
        self.description = description
        self.docs = docs
    }
}

/// Global (`Server Alerts`) and per-server (`<server> alerts`) Concept pages
/// loaded for evaluating an inbound `ServerEvent`.
public struct ServerAlertRules: Sendable, Equatable {
    public var globalPage: ServerAlertConceptPage?
    public var serverPage: ServerAlertConceptPage?
    public var serverConceptName: String
    public var childNames: [String]

    public init(
        globalPage: ServerAlertConceptPage? = nil,
        serverPage: ServerAlertConceptPage? = nil,
        serverConceptName: String,
        childNames: [String] = []
    ) {
        self.globalPage = globalPage
        self.serverPage = serverPage
        self.serverConceptName = serverConceptName
        self.childNames = childNames
    }

    /// True when either the global or per-server Concept page carries non-empty instructions/examples.
    public var hasRules: Bool {
        let global = globalPage?.docs.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let server = serverPage?.docs.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !global.isEmpty || !server.isEmpty
    }
}

/// Outcome of evaluating a freshly ingested `ServerEvent`.
public struct ServerAlertEvaluation: Sendable, Equatable {
    public var verdict: ServerEventVerdict
    public var reason: String
    public var usedModel: Bool

    public init(verdict: ServerEventVerdict, reason: String, usedModel: Bool = false) {
        self.verdict = verdict
        self.reason = reason
        self.usedModel = usedModel
    }
}

/// Concept naming, markdown formatting, and deterministic parsing helpers for
/// `Personal` -> `Server Alerts` -> `<server> alerts`.
public enum ServerAlertNaming {
    public static let personalRootName = "Personal"
    public static let serverAlertsName = "Server Alerts"
    public static let rulesHeading = "## Rules"
    public static let feedbackHeading = "## Learned Feedback"

    public static let personalDescription = "Personal preferences and instructions for Peel."
    public static let serverAlertsDescription =
        "Global alert filtering rules and learned feedback for Stadeum server notifications."

    public static func serverDescription(for conceptName: String) -> String {
        "Alert filtering rules and learned feedback for \(conceptName)."
    }

    /// Derives the per-server child Concept name under `Server Alerts`
    /// (e.g. `"stakwork alerts"`, `"infosec alerts"`).
    public static func serverConceptName(serverTitle: String?, origin: String) -> String {
        let base: String
        if let raw = serverTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            base = raw.lowercased()
        } else {
            base = hostLabel(from: origin)
        }
        if base.hasSuffix(" alerts") || base == "alerts" {
            return base
        }
        return "\(base) alerts"
    }

    /// Extracts a concise lowercase label from a server origin URL
    /// (e.g. `https://strut.stakwork.stadeum.ai` -> `"stakwork"`).
    public static func hostLabel(from origin: String) -> String {
        let normalized = InboxEnvelope.normalizeOrigin(origin)
        guard let host = URL(string: normalized)?.host?.lowercased(), !host.isEmpty else {
            return normalized.isEmpty ? "server" : normalized.lowercased()
        }
        let stripped = host.hasPrefix("strut.") ? String(host.dropFirst("strut.".count)) : host
        if let first = stripped.split(separator: ".").first, !first.isEmpty {
            return String(first)
        }
        return stripped
    }

    /// Formats one dated plain-English feedback example line for a Concept page.
    public static func formatFeedbackLine(
        event: ServerEvent,
        feedback: ServerEventFeedback,
        note: String? = nil,
        at: Date = Date()
    ) -> String {
        let day = dayString(at)
        let action: String = switch feedback {
        case .wanted: "Always alert me for this (wanted)"
        case .noisy: "Show less like this (noisy)"
        }
        let cleanTitle = sanitizeInline(event.title)
        var line = "- [\(day)] \(action): \"\(cleanTitle)\" (kind: \(event.kind), severity: \(event.severity), event: \(event.id))"
        if let rawNote = note?.trimmingCharacters(in: .whitespacesAndNewlines), !rawNote.isEmpty {
            line += " — \(sanitizeInline(rawNote))"
        }
        return line
    }

    /// Appends a dated feedback line under `## Learned Feedback`, replacing any
    /// prior feedback line for the same `eventID` so re-tapping feedback updates cleanly.
    public static func appendingFeedbackLine(
        _ line: String,
        eventID: String,
        to existingDocs: String?
    ) -> String {
        let marker = "event: \(eventID))"
        let trimmed = existingDocs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return "\(feedbackHeading)\n\(line)"
        }

        var lines = trimmed.components(separatedBy: "\n")
        if let existingIndex = lines.firstIndex(where: { $0.contains(marker) }) {
            lines[existingIndex] = line
            return lines.joined(separator: "\n")
        }

        if let headingIndex = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(feedbackHeading) == .orderedSame
        }) {
            // Insert at the end of the Learned Feedback section (before any next `## ` heading).
            var insertAt = lines.count
            for i in (headingIndex + 1)..<lines.count {
                if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("## ") {
                    insertAt = i
                    break
                }
            }
            lines.insert(line, at: insertAt)
            return lines.joined(separator: "\n")
        }

        return "\(trimmed)\n\n\(feedbackHeading)\n\(line)"
    }

    /// Appends a plain-English rule bullet under `## Rules` without duplicating an identical line.
    public static func appendingRuleLine(_ rule: String, to existingDocs: String?) -> String {
        let cleanRule = sanitizeInline(rule)
        guard !cleanRule.isEmpty else {
            return existingDocs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let bullet = cleanRule.hasPrefix("- ") ? cleanRule : "- \(cleanRule)"
        let trimmed = existingDocs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return "\(rulesHeading)\n\(bullet)"
        }

        var lines = trimmed.components(separatedBy: "\n")
        if lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(bullet) == .orderedSame }) {
            return trimmed
        }

        if let headingIndex = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(rulesHeading) == .orderedSame
        }) {
            var insertAt = lines.count
            for i in (headingIndex + 1)..<lines.count {
                if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("## ") {
                    insertAt = i
                    break
                }
            }
            lines.insert(bullet, at: insertAt)
            return lines.joined(separator: "\n")
        }

        return "\(rulesHeading)\n\(bullet)\n\n\(trimmed)"
    }

    private static func dayString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static func sanitizeInline(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Reads and writes the `Personal` -> `Server Alerts` (and per-server child)
/// Concept pages in the user's graph DB. Implemented in `PeelAgent`
/// (`StrutServerAlertConceptStore`) over `MemoryServer`.
public protocol ServerAlertRuleStore: Sendable {
    func readRules(serverTitle: String?, origin: String) async throws -> ServerAlertRules
    @discardableResult
    func saveGlobalRules(_ docs: String) async throws -> ServerAlertConceptPage
    @discardableResult
    func saveServerRules(_ docs: String, serverTitle: String?, origin: String) async throws -> ServerAlertConceptPage
    @discardableResult
    func appendRule(_ rule: String, serverTitle: String?, origin: String?) async throws -> ServerAlertConceptPage
    @discardableResult
    func recordFeedback(
        event: ServerEvent,
        feedback: ServerEventFeedback,
        serverTitle: String?,
        note: String?,
        at: Date
    ) async throws -> ServerAlertConceptPage
}

/// Optional model-backed classifier seam that evaluates plain-English rules from
/// `Personal` -> `Server Alerts` against an incoming `ServerEvent`.
public protocol ServerAlertClassifier: Sendable {
    func classify(
        event: ServerEvent,
        serverTitle: String?,
        rules: ServerAlertRules
    ) async throws -> ServerAlertEvaluation
}

/// Evaluates a freshly ingested `ServerEvent` into a persisted verdict
/// (`silent | digest | alert | urgent`) + reason without deleting raw rows.
public protocol ServerAlertEvaluator: Sendable {
    func evaluate(event: ServerEvent, serverTitle: String?) async -> ServerAlertEvaluation
}

/// Local alert evaluator wired into `ServerInboxWatcher`:
/// 1. Fast deterministic lifecycle & explicit rule/feedback checks (zero latency, works offline).
/// 2. Optional model-backed classification (`ServerAlertClassifier`) when plain-English
///    Concept rules exist and a local/configured model is reachable.
/// 3. Safe severity/kind fallback when offline, unconfigured, or if the model call fails.
public struct LocalServerAlertEvaluator: ServerAlertEvaluator, Sendable {
    private let ruleStore: (any ServerAlertRuleStore)?
    private let classifier: (any ServerAlertClassifier)?

    public init(
        ruleStore: (any ServerAlertRuleStore)? = nil,
        classifier: (any ServerAlertClassifier)? = nil
    ) {
        self.ruleStore = ruleStore
        self.classifier = classifier
    }

    public func evaluate(event: ServerEvent, serverTitle: String?) async -> ServerAlertEvaluation {
        // 1. Resolved proposal lifecycle updates never need a fresh alert.
        if event.kind == "proposal",
           let status = event.decodedEnvelope()?.proposalStatus?.lowercased(),
           Self.resolvedProposalStatuses.contains(status) {
            return ServerAlertEvaluation(
                verdict: .silent,
                reason: "Proposal already \(status)",
                usedModel: false
            )
        }

        // 2. Load Personal -> Server Alerts (+ per-server child) Concept rules best-effort.
        let rules: ServerAlertRules?
        if let ruleStore {
            rules = try? await ruleStore.readRules(serverTitle: serverTitle, origin: event.origin)
        } else {
            rules = nil
        }

        // 3. Fast deterministic checks on loaded Concept docs (per-server overrides global).
        if let rules, let deterministic = Self.deterministicMatch(event: event, rules: rules) {
            return deterministic
        }

        // 4. Model-backed classification when plain-English rules exist and a classifier is configured.
        if let rules, rules.hasRules, let classifier {
            if let classified = try? await classifier.classify(event: event, serverTitle: serverTitle, rules: rules),
               classified.verdict != .pending {
                return classified
            }
        }

        // 5. Safe offline / default fallback.
        return Self.defaultFallback(for: event, offlineFallback: rules?.hasRules == true && classifier != nil)
    }

    // MARK: - Deterministic matching & fallback

    private static let resolvedProposalStatuses: Set<String> = [
        "approved", "accepted", "rejected", "declined", "expired", "cancelled", "canceled",
    ]

    private static let muteAllDirectives: [String] = [
        "mute all",
        "silence all",
        "ignore all",
        "mode: muted",
        "mute this server",
    ]

    static func deterministicMatch(event: ServerEvent, rules: ServerAlertRules) -> ServerAlertEvaluation? {
        let orderedPages: [(scope: String, docs: String)] = [
            rules.serverPage.map { (scope: $0.name, docs: $0.docs) },
            rules.globalPage.map { (scope: $0.name, docs: $0.docs) },
        ].compactMap { $0 }

        for page in orderedPages {
            if let match = matchPage(event: event, scope: page.scope, docs: page.docs) {
                return match
            }
        }
        return nil
    }

    private static func matchPage(event: ServerEvent, scope: String, docs: String) -> ServerAlertEvaluation? {
        let lines = docs.components(separatedBy: .newlines)
        let normalizedTitle = event.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let eventMarker = "event: \(event.id.lowercased()))"
        let quotedTitle = "\"\(normalizedTitle)\""

        // Walk newest-last lines in reverse so the most recent explicit feedback wins.
        for rawLine in lines.reversed() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let lower = trimmed.lowercased()

            let isWantedFeedback = lower.contains("(wanted)") || lower.contains("always alert me for this")
            let isNoisyFeedback = lower.contains("(noisy)") || lower.contains("show less like this")
            if isWantedFeedback || isNoisyFeedback {
                let matchesEvent = lower.contains(eventMarker)
                let matchesTitle = !normalizedTitle.isEmpty && lower.contains(quotedTitle)
                if matchesEvent || matchesTitle {
                    if isWantedFeedback {
                        let severity = ServerEventSeverity(rawValue: event.severity) ?? .normal
                        let verdict: ServerEventVerdict = severity == .urgent ? .urgent : .alert
                        return ServerAlertEvaluation(
                            verdict: verdict,
                            reason: "Matched wanted feedback in \(scope)",
                            usedModel: false
                        )
                    } else {
                        return ServerAlertEvaluation(
                            verdict: .silent,
                            reason: "Matched noisy feedback in \(scope)",
                            usedModel: false
                        )
                    }
                }
            }
        }

        // Check explicit mute-all directives in non-feedback lines.
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let lower = trimmed.lowercased()
            let cleanBullet = lower.hasPrefix("- ") ? String(lower.dropFirst(2)).trimmingCharacters(in: .whitespaces) : lower
            if muteAllDirectives.contains(where: { cleanBullet == $0 || cleanBullet.hasPrefix("\($0) ") || cleanBullet.hasPrefix("\($0).") }) {
                return ServerAlertEvaluation(
                    verdict: .silent,
                    reason: "Muted by rule in \(scope)",
                    usedModel: false
                )
            }
        }

        return nil
    }

    public static func defaultFallback(for event: ServerEvent, offlineFallback: Bool = false) -> ServerAlertEvaluation {
        let suffix = offlineFallback ? " (offline fallback)" : " (default rule)"
        let severity = ServerEventSeverity(rawValue: event.severity) ?? .normal
        switch severity {
        case .urgent:
            return ServerAlertEvaluation(verdict: .urgent, reason: "Urgent \(event.kind)\(suffix)", usedModel: false)
        case .high:
            return ServerAlertEvaluation(verdict: .alert, reason: "High-severity \(event.kind)\(suffix)", usedModel: false)
        case .normal:
            if event.kind == "proposal" || event.kind == "mention" {
                return ServerAlertEvaluation(verdict: .alert, reason: "Actionable \(event.kind)\(suffix)", usedModel: false)
            }
            return ServerAlertEvaluation(verdict: .digest, reason: "Normal \(event.kind)\(suffix)", usedModel: false)
        case .info:
            return ServerAlertEvaluation(verdict: .silent, reason: "Informational \(event.kind)\(suffix)", usedModel: false)
        }
    }
}
