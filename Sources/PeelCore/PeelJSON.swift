import Foundation

// The JSON Peel keeps and sends to the servers it talks to (a linked Stadeum server,
// its strut): ISO 8601 dates, with or without fractions.

extension JSONDecoder {
    /// ISO 8601 dates, with or without fractions.
    static var peel: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = Date(iso8601: text) else {
                throw DecodingError.dataCorruptedError(in: try decoder.singleValueContainer(), debugDescription: "not ISO 8601: \(text)")
            }
            return date
        }
        return decoder
    }
}

extension JSONEncoder {
    /// What is kept and sent: ISO 8601 dates, keys in order, a `/` as itself.
    static var peel: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
