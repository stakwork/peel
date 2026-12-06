import Foundation
import Observation
import PeelCore

/// Apps on Peel's own local Mac strut (built by the agent or built-in).
@MainActor
@Observable
public final class LocalApps {
    /// The apps listed on Peel's local Mac strut, A–Z.
    public var apps: [WorkspaceApp] = []
    /// Reading Peel's local Mac strut for its apps.
    public private(set) var readingApps = false

    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readingKey: String?

    public init() {}

    /// Reads the person's own apps on Peel's local Mac strut. With a non-nil
    /// `key`, a read already under way with the same key is returned instead
    /// of restarting.
    @discardableResult
    public func read(
        own: @escaping @Sendable () async throws -> [WorkspaceApp],
        key: String? = nil,
        still: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never>? {
        if let key, let running = reading, readingKey == key { return running }
        reading?.cancel()
        readingApps = true
        readingKey = key
        reading = Task {
            defer {
                if !Task.isCancelled {
                    reading = nil
                    readingKey = nil
                    readingApps = false
                }
            }
            let fresh = try? await own()
            guard !Task.isCancelled, still() else { return }
            if let fresh {
                let listed = WorkspaceApp.ownFirst(fresh)
                if apps != listed { apps = listed }
            }
        }
        return reading
    }

    /// Stops any read under way.
    public func stopReading() {
        reading?.cancel()
        reading = nil
        readingKey = nil
        readingApps = false
    }

    /// Clears state when the account closes.
    public func close() {
        stopReading()
        apps = []
    }
}
