import Foundation
import PeelCore

/// A Talk session saved to disk after a call ends.
public struct TalkSavedSession: Identifiable, Codable, Sendable {
    public let id: String          // random UUID, stable across reads
    public let homeId: String      // TalkHome.id ("box:<url>" or "@development")
    public let homeName: String    // TalkHome.name, human-readable
    public let date: Date          // when the call ended
    public let lines: [TalkLine]

    /// The first line's text as a preview; nil when the transcript is empty.
    public var preview: String? { lines.first?.text }
}

/// Reads and writes saved Talk sessions, one JSON file each
/// (`<homeId>_<ISO8601>.json`) in the account's own folder
/// (`Profile.talkHistory`), so they go with the account.
public struct TalkHistoryStore: Sendable {
    private let folder: URL

    init(folder: URL) {
        self.folder = folder
    }

    // MARK: - Writing

    /// Saves `transcript` for `homeId` to a timestamped JSON file. Never throws.
    func save(transcript: TalkTranscript, homeId: String, homeName: String) {
        guard !transcript.lines.isEmpty else { return }
        let date = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: date)
            .replacingOccurrences(of: ":", with: "-")
        let filename = "\(Self.safeName(homeId))_\(timestamp).json"
        let session = TalkSavedSession(
            id: UUID().uuidString,
            homeId: homeId,
            homeName: homeName,
            date: date,
            lines: transcript.lines
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(session) else { return }
        makeFolder()
        try? data.write(to: folder.appendingPathComponent(filename), options: .atomic)
    }

    /// Removes one session for good.
    public func delete(_ session: TalkSavedSession) {
        for saved in saved(for: session.homeId) where saved.session.id == session.id {
            try? FileManager.default.removeItem(at: saved.file)
        }
    }

    /// Brings in what builds before 2026-12-30 kept in one folder for every
    /// account (`Profile.sharedTalkHistory`), and removes that folder. Sessions
    /// from before the account `began` were said on one forgotten since: they go
    /// too. A file that cannot be read or moved now stays for the next time.
    func take(from shared: URL, since began: () throws -> Date?) {
        guard let files = try? Self.files(in: shared), let began = try? began() else { return }
        makeFolder()
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            if let session = Self.session(data), session.date >= began {
                try? FileManager.default.moveItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
        if (try? Self.files(in: shared))?.isEmpty == true { try? FileManager.default.removeItem(at: shared) }
    }

    /// Never the folders above: an account being removed must not come back as a transcript.
    private func makeFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    // MARK: - Reading

    /// All saved sessions for `homeId`, newest first.
    public func sessions(for homeId: String) -> [TalkSavedSession] {
        saved(for: homeId).map(\.session).sorted { $0.date > $1.date }
    }

    private func saved(for homeId: String) -> [(file: URL, session: TalkSavedSession)] {
        ((try? Self.files(in: folder)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("\(Self.safeName(homeId))_") && $0.pathExtension == "json" }
            .compactMap { file in (try? Data(contentsOf: file)).flatMap(Self.session).map { (file, $0) } }
            // A file name is the id made safe, so two ids may share a prefix
            // (`box:https://a.example` and `box:https://a.example/lab`).
            .filter { $0.session.homeId == homeId }
    }

    private static func files(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    }

    private static func session(_ data: Data) -> TalkSavedSession? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TalkSavedSession.self, from: data)
    }

    /// `homeId` with the characters that are not safe in a filename replaced.
    private static func safeName(_ homeId: String) -> String {
        homeId.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
    }
}
