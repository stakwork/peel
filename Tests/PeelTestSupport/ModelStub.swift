import Foundation

/// A stand-in model provider's replies, for a strut run on this machine
/// with `ANTHROPIC_BASE_URL` pointed at an `HTTPStub`: no test calls a
/// real model.
public enum ModelStub {
    /// One streamed Anthropic reply calling `name` with `input`, as the
    /// AI SDK reads one.
    public static func toolUse(_ name: String, _ input: [String: Any]) -> String {
        func event(_ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return "event: \(object["type"] as? String ?? "")\ndata: \(data)\n\n"
        }
        let json = (try? JSONSerialization.data(withJSONObject: input)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let id = "toolu_\(UUID().uuidString.prefix(8))"
        return [
            event(["type": "message_start", "message": [
                "id": "msg_1", "type": "message", "role": "assistant", "model": "claude-sonnet-4-5", "content": [],
                "stop_reason": NSNull(), "stop_sequence": NSNull(), "usage": ["input_tokens": 10, "output_tokens": 1],
            ] as [String: Any]]),
            event(["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [:]] as [String: Any]]),
            event(["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": json]]),
            event(["type": "content_block_stop", "index": 0]),
            event(["type": "message_delta", "delta": ["stop_reason": "tool_use", "stop_sequence": NSNull()] as [String: Any], "usage": ["output_tokens": 5]]),
            event(["type": "message_stop"]),
        ].joined()
    }
}
