import Foundation
@testable import PeelCore

/// A `SecretItem` held in memory: what the Keychain backs in the app.
final class MemoryItem: SecretItem, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    /// As on a locked Mac, where the Keychain can't be read.
    private var isLocked = false

    init(_ data: Data? = nil) { self.data = data }

    var value: Data? { lock.withLock { data } }
    var locked: Bool {
        get { lock.withLock { isLocked } }
        set { lock.withLock { isLocked = newValue } }
    }

    func read() throws -> Data? {
        try lock.withLock {
            if isLocked { throw KeychainLocked() }
            return data
        }
    }
    func write(_ data: Data) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}
