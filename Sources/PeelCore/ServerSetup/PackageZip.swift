import Compression
import CryptoKit
import Foundation

/// A strut package's `.zip` read here, before strut sees it: only its
/// `server.json`, which Peel needs, and the digest strut will give the same
/// files, so what was read is known to be part of what strut installs.
/// Strut's own reader is the one that unpacks it and checks the rest.
public struct PackageZip: Sendable {
    /// strut's limits (its src/packages/archive.ts).
    static let maxFiles = 10_000, maxUnpacked = 256 << 20

    struct NotAZip: Error {}

    /// `sha256:<hex>` over every file, as strut counts it.
    public let digest: String
    /// `server.json`, at the top of the zip.
    public let serverFile: Data?

    /// Throws for anything that is not a plain zip, or names a file twice:
    /// which of the two counts would depend on the reader.
    public init(_ zip: Data) throws {
        let bytes = [UInt8](zip)
        func number(_ at: Int, _ size: Int) throws -> Int {
            guard at >= 0, at + size <= bytes.count else { throw NotAZip() }
            return (0..<size).reversed().reduce(0) { $0 << 8 | Int(bytes[at + $1]) }
        }
        // The end record, before a comment of at most 64 KiB.
        let first = max(0, bytes.count - 22 - 0xFFFF)
        guard bytes.count >= 22, let end = try (first...(bytes.count - 22)).last(where: { try number($0, 4) == 0x0605_4B50 }) else { throw NotAZip() }
        let count = try number(end + 10, 2)
        guard count <= Self.maxFiles else { throw NotAZip() }
        var at = try number(end + 16, 4), total = 0
        var hashes: [String: String] = [:]
        var serverFile: Data?
        for _ in 0..<count {
            guard try number(at, 4) == 0x0201_4B50, try number(at + 8, 2) & 1 == 0 else { throw NotAZip() }
            let method = try number(at + 10, 2), packed = try number(at + 20, 4), size = try number(at + 24, 4)
            let nameSize = try number(at + 28, 2), local = try number(at + 42, 4)
            guard at + 46 + nameSize <= bytes.count,
                  let name = String(validating: bytes[(at + 46)..<(at + 46 + nameSize)], as: UTF8.self) else { throw NotAZip() }
            at += 46 + nameSize + (try number(at + 30, 2)) + (try number(at + 32, 2))
            if name.hasSuffix("/") { continue }
            total += size
            guard total <= Self.maxUnpacked, try number(local, 4) == 0x0403_4B50 else { throw NotAZip() }
            let start = local + 30 + (try number(local + 26, 2)) + (try number(local + 28, 2))
            guard start + packed <= bytes.count else { throw NotAZip() }
            let file = try Self.unpack(bytes[start..<(start + packed)], method: method, size: size)
            // By bytes: Swift takes two spellings of é for one name.
            guard hashes.updateValue(SHA256.hash(data: file).hex, forKey: name) == nil else { throw NotAZip() }
            if name == "server.json" { serverFile = file }
        }
        digest = Self.digest(hashes)
        self.serverFile = serverFile
    }

    private static func unpack(_ packed: ArraySlice<UInt8>, method: Int, size: Int) throws -> Data {
        switch method {
        case 0:
            guard packed.count == size else { throw NotAZip() }
            return Data(packed)
        case 8:
            guard size > 0 else { return Data() }
            // One byte more than it says, so one that is longer shows.
            var out = Data(count: size + 1)
            let written = out.withUnsafeMutableBytes { out in
                packed.withUnsafeBytes { packed in
                    guard let to = out.bindMemory(to: UInt8.self).baseAddress, let from = packed.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(to, size + 1, from, packed.count, nil, COMPRESSION_ZLIB)
                }
            }
            guard written == size else { throw NotAZip() }
            return out.prefix(size)
        default: throw NotAZip()
        }
    }

    /// strut's `hashTree`: each path and its file's hash, in JavaScript's order.
    private static func digest(_ hashes: [String: String]) -> String {
        var all = SHA256()
        for (name, hash) in hashes.sorted(by: { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }) {
            all.update(data: Data("\(name)\0\(hash)\n".utf8))
        }
        return "sha256:" + all.finalize().hex
    }

    /// `files` as a zip, uncompressed: the same files always make the same bytes.
    public static func make(_ files: [String: Data]) -> Data {
        var out = Data(), list = Data()
        /// Each value in its number of bytes. A list, as Xcode 26.2 gives up on a long sum.
        func numbers(_ fields: [(value: Int, size: Int)]) -> Data {
            var bytes = Data()
            for (value, size) in fields {
                for at in 0..<size { bytes.append(UInt8(value >> (8 * at) & 0xFF)) }
            }
            return bytes
        }
        for (name, file) in files.sorted(by: { $0.key < $1.key }) {
            let name = Data(name.utf8), at = out.count
            // Version, UTF-8 names, stored, 1980-01-01, then what the two headers share.
            let shared = numbers([(20, 2), (0x0800, 2), (0, 2), (0, 2), (33, 2),
                                  (Int(crc32(file)), 4), (file.count, 4), (file.count, 4), (name.count, 2), (0, 2)])
            out += numbers([(0x0403_4B50, 4)])
            for part in [shared, name, file] { out += part }
            list += numbers([(0x0201_4B50, 4), (20, 2)])
            list += shared
            list += numbers([(0, 2), (0, 2), (0, 2), (0, 4), (at, 4)])
            list += name
        }
        let end = numbers([(0x0605_4B50, 4), (0, 4), (files.count, 2), (files.count, 2), (list.count, 4), (out.count, 4), (0, 2)])
        return out + list + end
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 }
        }
    }
}
