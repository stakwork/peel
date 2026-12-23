import Foundation

/// Classifies and formats strut agent run errors so automations, local run
/// polling on Mac, and bridge error replies on Mac & iOS all share one rule
/// and never show raw JSON or API key fragments.
public enum AgentErrorClassifier {
    /// `text` with anything shaped like a key replaced by "[key]": `sk-…`,
    /// `sk-ant-…`, `sk-or-…` (and `rk-`, `pk-`), masked forms like
    /// `sk-ab***yz` or `sk-…****abcd` too, glued to a word by `_` or `=`
    /// as well, up to a space, quote or bracket; a full stop after one stays.
    public static func maskingKeys(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?<![A-Za-z0-9])(sk|rk|pk)-[^\s"'(),:;\[\]{}<>]*[^\s"'(),:;\[\]{}<>.]"#,
            with: "[key]",
            options: .regularExpression
        )
    }

    /// True when `message` is an agent step model call refused with HTTP 401
    /// (with or without the `on <model>` segment strut includes). Other steps
    /// (such as `git/push`) may report their own HTTP 401 and do not match.
    public static func isKeyRejected(_ message: String) -> Bool {
        message.contains(#/^agent failed after \d+ step\(s\)(?: on [^\n:]+)?: .*\(HTTP 401\b/#.dotMatchesNewlines())
    }

    /// True when `message` is an agent step model call refused with HTTP 403.
    public static func isAccessDenied(_ message: String) -> Bool {
        message.contains(#/^agent failed after \d+ step\(s\)(?: on [^\n:]+)?: .*\(HTTP 403\b/#.dotMatchesNewlines())
    }

    /// True when `message` is an agent step model call refused with HTTP 401 or 403.
    public static func isAuthError(_ message: String) -> Bool {
        isKeyRejected(message) || isAccessDenied(message)
    }

    /// True when strut reported no default model is configured.
    public static func isNoModel(_ message: String) -> Bool {
        message.contains("(STRUT_DEFAULT_MODEL is not set)")
    }

    /// The provider a refusal names: Anthropic's header or model prefix,
    /// OpenAI's, OpenRouter's or Google's address/prefix; nil when it names none.
    public static func provider(in message: String) -> AgentProvider? {
        let words = message.lowercased()
        if words.contains("x-api-key") || words.contains(" on anthropic/") { return .anthropic }
        if words.contains("openrouter") { return .openRouter }
        if words.contains("openai.com") || words.contains(" on openai/") { return .openAI }
        if words.contains("x-goog-api-key") || words.contains("googleapis.com") || words.contains(" on google/") { return .google }
        return nil
    }

    /// Strips strut's `agent failed after N step(s)[ on <model>]: ` prefix and
    /// trailing `(HTTP …)` / `(STRUT_…)` details.
    public static func shortened(_ message: String) -> String {
        var text = message
        for tail in [" (HTTP ", " (STRUT_"] {
            if let cut = text.range(of: tail) { text = String(text[..<cut.lowerBound]) }
        }
        if let prefix = text.firstMatch(of: #/^agent(?: failed after \d+ step\(s\)(?: on [^\n:]+)?)?: /#) {
            text.removeSubrange(prefix.range)
        }
        return text.isEmpty ? message : text
    }

    /// User-friendly message for a rejected API key in the agent chat.
    public static func keyRejectedMessage(for provider: AgentProvider?) -> String {
        if let provider {
            return String(localized: "Your \(provider.name) API key was rejected. Check your key in Peel settings.", table: "Shared")
        }
        return String(localized: "Your model API key was rejected. Check your key in Peel settings.", table: "Shared")
    }

    /// User-friendly message for a failed local strut run in the agent DM.
    public static func agentDMMessage(for rawError: String) -> String {
        if isKeyRejected(rawError) {
            return keyRejectedMessage(for: provider(in: rawError))
        }
        if isNoModel(rawError) {
            return String(localized: "No model is connected. Connect one in Peel settings.", table: "Shared")
        }
        let clean = maskingKeys(shortened(rawError)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return String(localized: "The assistant couldn't finish that reply.", table: "Shared")
        }
        return String(localized: "The assistant couldn't reply: \(clean)", table: "Shared")
    }

    /// If `text` is a raw bridge error reply (e.g. `"Sorry, that didn't work:
    /// agent failed after 0 step(s) on … (HTTP 401: …)"`), returns a clean,
    /// user-friendly message without raw JSON or key fragments; nil otherwise.
    public static func friendlyBridgeReply(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "Sorry, that didn't work:"
        guard trimmed.hasPrefix(prefix) else { return nil }
        let inner = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        if isKeyRejected(inner) {
            return keyRejectedMessage(for: provider(in: inner))
        }
        if isNoModel(inner) {
            return String(localized: "No model is connected. Connect one in Peel settings.", table: "Shared")
        }
        return nil
    }
}
