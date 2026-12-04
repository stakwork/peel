import Foundation
import Observation
import PeelCore

/// The apps listed from the person's own strut, the Mac's (`readApps`): the
/// iPhone has no strut of its own, and each linked Stadeum server's apps are
/// `Boxes`'. Right after launch the list is empty until the strut answers.
@MainActor @Observable
public final class OwnApps {
    /// The person's own apps, A–Z (`WorkspaceApp.ownFirst`).
    public var apps: [WorkspaceApp] = []
    /// Whether a read of `apps` is under way.
    public private(set) var readingApps = false

    @ObservationIgnored private var reading: Task<Void, Never>?
    /// The `key` the read under way was started with (`readApps`), nil for none.
    @ObservationIgnored private var readingKey: String?

    public init() {}

    /// Reads the apps again with `own` (Peel's own strut). A newer read
    /// replaces one under way; what cannot be read keeps what it last
    /// listed, except a strut that refuses (401, 403, 404: access lost),
    /// which lists none. `still` says, when the read answers, whether what
    /// it read from is still in use (the same strut). With a non-nil `key`,
    /// a read under way that was started with the same key is the read asked
    /// for: it is returned, not cut short and started again. The read, for a
    /// caller that waits for it (a pull to refresh).
    @discardableResult
    public func readApps(
        own: @escaping @Sendable () async throws -> [WorkspaceApp],
        key: String? = nil,
        still: @escaping @MainActor () -> Bool = { true }
    ) -> Task<Void, Never>? {
        if let key, let running = reading, readingKey == key { return running }
        reading?.cancel()
        readingApps = true
        readingKey = key
        reading = Task {
            // Done, unless a newer read took its place.
            defer {
                if !Task.isCancelled {
                    reading = nil
                    readingKey = nil
                    readingApps = false
                }
            }
            let outcome: Result<[WorkspaceApp], AppsReadFailure>
            do { outcome = .success(try await own()) } catch { outcome = .failure(AppsReadFailure(error)) }
            guard !Task.isCancelled, still() else { return }
            switch outcome {
            case .success(let fresh):
                let listed = WorkspaceApp.ownFirst(fresh)
                if apps != listed { apps = listed }
            case .failure(let failure) where failure.lostAccess:
                if !apps.isEmpty { apps = [] }
            case .failure:
                break
            }
        }
        return reading
    }

    /// Stops a read of the apps under way: what it read is not kept.
    public func stopReadingApps() {
        reading?.cancel()
        reading = nil
        readingKey = nil
        readingApps = false
    }
}
