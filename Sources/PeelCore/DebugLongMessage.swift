#if DEBUG
import Foundation

/// A very long message for trying the long-message preview and reader on a
/// device or Mac that has none (Debug builds only, never stored): shown at
/// the end of the open chat while the `PeelDebugLongMessage` default is on,
/// as a launch argument (`-PeelDebugLongMessage YES`) or `defaults write`.
public enum DebugLongMessage {
    public static let defaultsKey = "PeelDebugLongMessage"

    /// Whether it is switched on for this run.
    public static var isOn: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }

    /// The message: from the other side of `chat`, just after `after`.
    public static func message(in chat: String, after: Message?) -> Message {
        let timestamp = (after?.timestamp ?? Int64(Date().timeIntervalSince1970 * 1000)) + 1
        return Message(
            id: nil, uuid: "peel-debug-long-message", serverIndex: nil, type: MessageType.text, chat: chat,
            fromMe: false, sender: nil, body: nil, content: text, msat: nil, timestamp: timestamp, tag: nil,
            paymentHash: nil, status: nil, replyUUID: nil, threadUUID: nil, amountMsat: nil
        )
    }

    /// About 3,500 lines and 230K characters, like the tribe catalogue that
    /// froze the list: a heading, items, a few links, a code block, and one
    /// very long line at the end.
    public static let text: String = {
        var lines = ["# Nightly inventory report", "", "Every task the box tracks, with its status:", ""]
        for item in 1...3_400 {
            var line = "- Item \(item): catalogue description for task #\(item), owner team-\(item % 17), status \(item % 5 == 0 ? "**blocked**" : "open")"
            if item % 250 == 0 { line += " · details https://example.com/tasks/\(item)" }
            lines.append(line)
        }
        lines += ["", "```", "summary --all --since yesterday"]
        lines += (1...40).map { "  task-\($0): ok" }
        lines += ["```", ""]
        lines.append((1...4_000).map { "word\($0)" }.joined(separator: " "))
        lines += ["", "End of report."]
        return lines.joined(separator: "\n")
    }()
}
#endif
