import Foundation

/// JSON as strut-run signs it (strut-run's docs/FORMATS.md): objects,
/// arrays, strings, booleans and whole numbers below 2^53, and nothing
/// else. `init(_:)` is strict where Foundation's reader is not: a duplicate
/// key, a null, a fraction or anything after the value is refused, so what
/// Peel shows and what a runner reads can never be two different things.
/// `canonical` is its RFC 8785 (JCS) form, the bytes every signature and
/// hash is over.
enum SignedJSON: Sendable, Equatable {
    case string(String)
    case int(Int64)
    case bool(Bool)
    case array([SignedJSON])
    case object([String: SignedJSON])

    /// The largest number RFC 8785 writes exactly: 2^53 - 1.
    static let maxInt: Int64 = 9_007_199_254_740_991
    /// The store's limit for an object.
    static let maxBytes = 1 << 20

    struct Unreadable: Error {}

    init(_ data: Data) throws {
        guard data.count <= Self.maxBytes else { throw Unreadable() }
        var reader = Reader(bytes: [UInt8](data))
        self = try reader.document()
    }

    /// Something a person signed (Baklava's own rules): in the canonical form
    /// already, at most 64 KiB, 16 deep, with plain keys. Whatever is signed
    /// has one spelling, so its bytes are what was shown.
    init(message data: Data) throws {
        guard data.count <= Self.maxMessage else { throw Unreadable() }
        self = try SignedJSON(data)
        guard isMessage, canonical == data else { throw Unreadable() }
    }

    static let maxMessage = 64 * 1024

    /// Whether it may be part of something signed.
    var isMessage: Bool { isMessage(open: 0) }

    private func isMessage(open: Int) -> Bool {
        switch self {
        case .string, .int, .bool: true
        case .array(let values): open < 16 && values.allSatisfy { $0.isMessage(open: open + 1) }
        case .object(let fields):
            open < 16 && fields.allSatisfy { key, value in
                key.wholeMatch(of: /[A-Za-z0-9_.:\/\-]{1,128}/) != nil && value.isMessage(open: open + 1)
            }
        }
    }

    var string: String? { if case .string(let value) = self { value } else { nil } }
    var int: Int64? { if case .int(let value) = self { value } else { nil } }
    var array: [SignedJSON]? { if case .array(let value) = self { value } else { nil } }
    var object: [String: SignedJSON]? { if case .object(let value) = self { value } else { nil } }

    // MARK: RFC 8785

    var canonical: Data {
        var out = Data()
        write(to: &out)
        return out
    }

    private func write(to out: inout Data) {
        switch self {
        case .string(let value): Self.write(value, to: &out)
        case .int(let value): out.append(contentsOf: String(value).utf8)
        case .bool(let value): out.append(contentsOf: (value ? "true" : "false").utf8)
        case .array(let values):
            out.append(UInt8(ascii: "["))
            for (index, value) in values.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                value.write(to: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let fields):
            out.append(UInt8(ascii: "{"))
            // By UTF-16 code units, as RFC 8785 orders them; not Swift's own order.
            let sorted = fields.sorted { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }
            for (index, field) in sorted.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                Self.write(field.key, to: &out)
                out.append(UInt8(ascii: ":"))
                field.value.write(to: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func write(_ text: String, to out: inout Data) {
        out.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case 0x22: out.append(contentsOf: Array("\\\"".utf8))
            case 0x5C: out.append(contentsOf: Array("\\\\".utf8))
            case 0x08: out.append(contentsOf: Array("\\b".utf8))
            case 0x09: out.append(contentsOf: Array("\\t".utf8))
            case 0x0A: out.append(contentsOf: Array("\\n".utf8))
            case 0x0C: out.append(contentsOf: Array("\\f".utf8))
            case 0x0D: out.append(contentsOf: Array("\\r".utf8))
            case 0..<0x20: out.append(contentsOf: Array(String(format: "\\u%04x", byte).utf8))
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    // MARK: Reading

    private struct Reader {
        let bytes: [UInt8]
        var at = 0

        mutating func document() throws -> SignedJSON {
            let value = try value(depth: 0)
            space()
            guard at == bytes.count else { throw Unreadable() }
            return value
        }

        private mutating func space() {
            while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
        }

        private mutating func next() throws -> UInt8 {
            guard at < bytes.count else { throw Unreadable() }
            defer { at += 1 }
            return bytes[at]
        }

        /// The next byte that is not space, left where it is.
        private mutating func peek() throws -> UInt8 {
            space()
            guard at < bytes.count else { throw Unreadable() }
            return bytes[at]
        }

        private mutating func expect(_ text: StaticString) throws {
            for byte in text.description.utf8 { guard try next() == byte else { throw Unreadable() } }
        }

        private mutating func value(depth: Int) throws -> SignedJSON {
            guard depth < 32 else { throw Unreadable() }
            switch try peek() {
            case UInt8(ascii: "{"): return try object(depth: depth)
            case UInt8(ascii: "["): return try array(depth: depth)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            default: return .int(try number())
            }
        }

        private mutating func object(depth: Int) throws -> SignedJSON {
            at += 1
            var fields: [String: SignedJSON] = [:]
            if try peek() == UInt8(ascii: "}") { at += 1; return .object(fields) }
            while true {
                guard try peek() == UInt8(ascii: "\"") else { throw Unreadable() }
                let key = try string()
                guard try peek() == UInt8(ascii: ":") else { throw Unreadable() }
                at += 1
                // Twice the same key: which one counts depends on the reader.
                guard fields.updateValue(try value(depth: depth + 1), forKey: key) == nil else { throw Unreadable() }
                switch try peek() {
                case UInt8(ascii: ","): at += 1
                case UInt8(ascii: "}"): at += 1; return .object(fields)
                default: throw Unreadable()
                }
            }
        }

        private mutating func array(depth: Int) throws -> SignedJSON {
            at += 1
            var values: [SignedJSON] = []
            if try peek() == UInt8(ascii: "]") { at += 1; return .array(values) }
            while true {
                values.append(try value(depth: depth + 1))
                switch try peek() {
                case UInt8(ascii: ","): at += 1
                case UInt8(ascii: "]"): at += 1; return .array(values)
                default: throw Unreadable()
                }
            }
        }

        private mutating func number() throws -> Int64 {
            let start = at
            if bytes[at] == UInt8(ascii: "-") { at += 1 }
            let digits = at
            while at < bytes.count, (0x30...0x39).contains(bytes[at]) { at += 1 }
            let count = at - digits
            // No leading zero, no -0, no fraction or exponent.
            guard count > 0, count <= 16, bytes[digits] != 0x30 || (count == 1 && digits == start),
                  at == bytes.count || ![UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E")].contains(bytes[at]),
                  let value = Int64(String(decoding: bytes[start..<at], as: UTF8.self)),
                  abs(value) <= SignedJSON.maxInt else { throw Unreadable() }
            return value
        }

        private mutating func string() throws -> String {
            at += 1
            var out: [UInt8] = []
            while true {
                let byte = try next()
                switch byte {
                case UInt8(ascii: "\""):
                    guard let text = String(validating: out, as: UTF8.self) else { throw Unreadable() }
                    return text
                case UInt8(ascii: "\\"): try escape(into: &out)
                case 0..<0x20: throw Unreadable()
                default: out.append(byte)
                }
            }
        }

        private mutating func escape(into out: inout [UInt8]) throws {
            switch try next() {
            case UInt8(ascii: "\""): out.append(0x22)
            case UInt8(ascii: "\\"): out.append(0x5C)
            case UInt8(ascii: "/"): out.append(0x2F)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"):
                var units = [try unit()]
                if UTF16.isLeadSurrogate(units[0]) {
                    try expect("\\u")
                    units.append(try unit())
                }
                // A lone surrogate is no text: refused, never replaced.
                guard let text = String(validating: units, as: UTF16.self) else { throw Unreadable() }
                out.append(contentsOf: text.utf8)
            default: throw Unreadable()
            }
        }

        private mutating func unit() throws -> UInt16 {
            var value: UInt16 = 0
            for _ in 0..<4 {
                guard let digit = Character(UnicodeScalar(try next())).hexDigitValue else { throw Unreadable() }
                value = value << 4 | UInt16(digit)
            }
            return value
        }
    }
}

/// An object read field by field: every field must be asked for, so an
/// unknown one is refused (`done`), never skipped.
struct SignedFields {
    private var fields: [String: SignedJSON]

    init(_ json: SignedJSON?) throws {
        guard let fields = json?.object else { throw SignedJSON.Unreadable() }
        self.fields = fields
    }

    mutating func optional(_ name: String) -> SignedJSON? { fields.removeValue(forKey: name) }

    mutating func value(_ name: String) throws -> SignedJSON {
        guard let value = optional(name) else { throw SignedJSON.Unreadable() }
        return value
    }

    mutating func string(_ name: String) throws -> String {
        guard let value = try value(name).string, !value.isEmpty else { throw SignedJSON.Unreadable() }
        return value
    }

    mutating func int(_ name: String) throws -> Int64 {
        guard let value = try value(name).int else { throw SignedJSON.Unreadable() }
        return value
    }

    /// Lowercase hex of exactly `bytes` bytes.
    mutating func hex(_ name: String, bytes: Int) throws -> String {
        let text = try string(name)
        guard text.utf8.count == bytes * 2, text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
        else { throw SignedJSON.Unreadable() }
        return text
    }

    /// Lowercase hex of any whole number of bytes, at least one.
    mutating func hex(_ name: String) throws -> String {
        guard let count = fields[name]?.string?.utf8.count, count.isMultiple(of: 2) else { throw SignedJSON.Unreadable() }
        return try hex(name, bytes: count / 2)
    }

    /// A list of at least one name, each one `isName` takes and none twice.
    static func names(_ json: SignedJSON, _ isName: (String) -> Bool) throws -> [String] {
        guard let list = json.array, !list.isEmpty else { throw SignedJSON.Unreadable() }
        let names = list.compactMap(\.string).filter(isName)
        guard names.count == list.count, Set(names).count == names.count else { throw SignedJSON.Unreadable() }
        return names
    }

    /// Every field was read.
    func done() throws {
        guard fields.isEmpty else { throw SignedJSON.Unreadable() }
    }
}

/// Text from elsewhere that every reader takes the same way.
public enum StrictJSON {
    /// Whether `data` is JSON with no name in it twice: readers differ on which of the two counts.
    public static func isRead(_ data: Data) -> Bool { (try? SignedJSON(data)) != nil }
}
