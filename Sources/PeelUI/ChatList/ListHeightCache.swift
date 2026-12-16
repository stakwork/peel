import Foundation

/// Bounded per-list cache of measured row heights (`Double`), keyed by list
/// (`ComposerID`), layout bucket (width + typography/mode traits), and row id
/// + exact `Equatable` row version. Kept on `AppModel` so switching chats or
/// sections and returning reuses exact heights with no re-measuring.
@MainActor
public final class ListHeightCache {
    public struct LayoutKey: Hashable, Sendable {
        /// Width rounded to 0.5 pt (matching `MessageTableEngine`'s 0.5 pt width check).
        public let widthHalfPoints: Int
        /// Caller-defined layout traits (Dynamic Type, layout direction, row mode).
        public let traits: Int

        public init(width: Double, traits: Int) {
            self.widthHalfPoints = Int((width * 2).rounded())
            self.traits = traits
        }
    }

    private struct BucketKey: Hashable {
        let list: ComposerID
        let layout: LayoutKey
    }

    @MainActor
    private struct Entry {
        let matches: @MainActor (Any) -> Bool
        var height: Double
    }

    @MainActor
    private struct Bucket {
        var entries: [String: Entry] = [:]
        var order: [String] = []
    }

    private let maxBuckets: Int
    private let maxEntriesPerBucket: Int
    /// Most recently used last.
    private var bucketOrder: [BucketKey] = []
    private var buckets: [BucketKey: Bucket] = [:]

    public init(maxBuckets: Int = 32, maxEntriesPerBucket: Int = 1_000) {
        self.maxBuckets = max(maxBuckets, 1)
        self.maxEntriesPerBucket = max(maxEntriesPerBucket, 1)
    }

    /// The cached height for `id` when `version` matches what was measured at
    /// `layout` in `list`; `nil` on any miss or version change.
    public func height<Version: Equatable>(
        for id: String, version: Version, in list: ComposerID, layout: LayoutKey
    ) -> Double? {
        let key = BucketKey(list: list, layout: layout)
        guard let entry = buckets[key]?.entries[id], entry.matches(version) else { return nil }
        touch(key)
        return entry.height
    }

    /// Records the measured `height` for `id` at `version` in `list` and `layout`.
    public func set<Version: Equatable>(
        _ height: Double, for id: String, version: Version, in list: ComposerID, layout: LayoutKey
    ) {
        let key = BucketKey(list: list, layout: layout)
        var bucket = buckets[key] ?? Bucket()
        let isNew = bucket.entries[id] == nil
        bucket.entries[id] = Entry(matches: { ($0 as? Version) == version }, height: height)
        if isNew {
            bucket.order.append(id)
            while bucket.entries.count > maxEntriesPerBucket, !bucket.order.isEmpty {
                let evicted = bucket.order.removeFirst()
                bucket.entries.removeValue(forKey: evicted)
            }
        }
        buckets[key] = bucket
        touch(key)
        while bucketOrder.count > maxBuckets {
            let evicted = bucketOrder.removeFirst()
            buckets.removeValue(forKey: evicted)
        }
    }

    /// Clears every cached height (account reset / sign-out).
    public func removeAll() {
        bucketOrder.removeAll()
        buckets.removeAll()
    }

    /// Number of active `(list, layout)` buckets kept.
    public var bucketCount: Int { buckets.count }

    private func touch(_ key: BucketKey) {
        if bucketOrder.last == key { return }
        if let index = bucketOrder.firstIndex(of: key) { bucketOrder.remove(at: index) }
        bucketOrder.append(key)
    }
}
