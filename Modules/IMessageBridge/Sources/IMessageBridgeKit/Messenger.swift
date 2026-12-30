import Foundation

public struct Destination: Sendable, Equatable {
    public var address: String
    public var isGroup: Bool
    public init(address: String, isGroup: Bool) { self.address = address; self.isGroup = isGroup }
}

public protocol Messenger: Sendable {
    func send(_ text: String, to destination: Destination) async throws
}

public struct ScriptFailed: Error, CustomStringConvertible {
    public let description: String
}

/// Sends through the Messages app with `osascript`. The text and address go
/// as arguments to the script's `run` handler, never into its source.
public struct OsascriptMessenger: Messenger {
    public init() {}

    static let directScript = [
        "on run argv",
        "tell application \"Messages\"",
        "set theService to 1st account whose service type = iMessage",
        "set theBuddy to participant (item 1 of argv) of theService",
        "send (item 2 of argv) to theBuddy",
        "end tell",
        "end run",
    ]
    static let groupScript = [
        "on run argv",
        "tell application \"Messages\"",
        "set theChat to chat id (item 1 of argv)",
        "send (item 2 of argv) to theChat",
        "end tell",
        "end run",
    ]

    /// The `osascript` arguments for a send.
    public static func arguments(for text: String, to destination: Destination) -> [String] {
        let lines = destination.isGroup ? groupScript : directScript
        return lines.flatMap { ["-e", $0] } + [destination.address, text]
    }

    public func send(_ text: String, to destination: Destination) async throws {
        let arguments = Self.arguments(for: text, to: destination)
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/osascript")
            process.arguments = arguments
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            let message = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw ScriptFailed(description: text.isEmpty ? "osascript exited \(process.terminationStatus)" : text)
            }
        }.value
    }
}
