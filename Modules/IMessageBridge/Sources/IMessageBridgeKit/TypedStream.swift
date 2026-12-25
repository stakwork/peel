import Foundation

/// Newer macOS keeps a message's text only in `attributedBody`, an archived
/// NSAttributedString (typedstream). This reads the plain string out of it:
/// after the "NSString" class name comes a `+` marker, a length (one byte, or
/// 0x81 and two bytes, or 0x82 and four, little-endian) and the UTF-8 text.
public enum TypedStream {
    public static func text(in data: Data?) -> String? {
        guard let data else { return nil }
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard bytes.count > marker.count, let at = find(marker, in: bytes) else { return nil }
        var i = at + marker.count
        let limit = min(bytes.count, i + 8)
        while i < limit, bytes[i] != 0x2b { i += 1 }
        guard i < limit else { return nil }
        i += 1
        guard i < bytes.count else { return nil }
        let first = bytes[i]
        i += 1
        let size: Int
        switch first {
        case 0x81: size = 2
        case 0x82: size = 4
        case 0x80, 0x83...: return nil
        default: size = 0
        }
        var length = Int(first)
        if size > 0 {
            guard i + size <= bytes.count else { return nil }
            length = 0
            for k in 0..<size { length |= Int(bytes[i + k]) << (8 * k) }
            i += size
        }
        guard length >= 0, i + length <= bytes.count else { return nil }
        return String(bytes: bytes[i..<i + length], encoding: .utf8)
    }

    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for start in 0...(hay.count - needle.count) where hay[start] == needle[0] {
            if Array(hay[start..<start + needle.count]) == needle { return start }
        }
        return nil
    }
}
