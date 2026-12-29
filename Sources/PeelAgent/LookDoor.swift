import Foundation
import Network
import os
import PeelCore

/// Where this Mac's own strut asks Peel for a closer look at the person's
/// server, or for something done there (docs/strut-run.md, "An hour of looking"
/// and "The assistant asks for a change"): `POST /look` and `POST /do` on
/// 127.0.0.1, at a port and with a token new each time, which strut alone is
/// given (`AutomationsClient.useLookDoor`). Never over Sphinx, as a device
/// request is: an answer can be a megabyte, and only this Mac may ask.
public final class LookDoor: Sendable {
    public typealias Handler = @Sendable (Data) async -> Data

    /// The most a question may be.
    private static let most = 64 * 1024

    private let listener: NWListener
    public let port: Int
    let token: String

    public init(does: @escaping Handler = { _ in Data() }, _ looks: @escaping Handler) async throws {
        let handlers = ["POST /look HTTP/1.1": looks, "POST /do HTTP/1.1": does]
        let token = try BundledStrut.newKey()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .userInitiated))
            Task { await Self.serve(connection, token: token, handlers) }
        }
        let ready = OSAllocatedUnfairLock(initialState: false)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                let result: Result<UInt16, any Error>
                switch state {
                case .ready: result = .success(listener.port?.rawValue ?? 0)
                case .failed(let error): result = .failure(error)
                case .cancelled: result = .failure(CancellationError())
                default: return
                }
                guard !ready.withLock({ done in defer { done = true }; return done }) else { return }
                continuation.resume(with: result)
            }
            listener.start(queue: .global(qos: .userInitiated))
        }
        (self.listener, self.port, self.token) = (listener, Int(port), token)
    }

    public func close() { listener.cancel() }

    deinit { listener.cancel() }

    private static func serve(_ connection: NWConnection, token: String, _ handlers: [String: Handler]) async {
        // One that never says what it wants is not held.
        let late = Task {
            try await Task.sleep(for: .seconds(10))
            connection.cancel()
        }
        let request = await read(connection)
        late.cancel()
        guard let request else { return connection.cancel() }
        // A page in a browser can reach this port, and has no token.
        guard let handler = handlers[request.line], request.headers["authorization"] == "Bearer \(token)" else {
            return send(Data(), status: "403 Forbidden", on: connection)
        }
        send(await handler(request.body), status: "200 OK", on: connection)
    }

    private static func send(_ body: Data, status: String, on connection: NWConnection) {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    private struct Request {
        let line: String
        let headers: [String: String]
        let body: Data
    }

    /// The whole request, or nil when it is too big, cut short or no HTTP.
    private static func read(_ connection: NWConnection) async -> Request? {
        var data = Data()
        while data.count <= most {
            let (more, ended): (Data?, Bool) = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    continuation.resume(returning: (data, complete || error != nil))
                }
            }
            data += more ?? Data()
            if let end = data.firstRange(of: Data("\r\n\r\n".utf8)) {
                var lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                let line = lines.removeFirst()
                let headers = Dictionary(lines.compactMap { header in
                    header.firstIndex(of: ":").map {
                        (header[..<$0].lowercased(), header[header.index(after: $0)...].trimmingCharacters(in: .whitespaces))
                    }
                }, uniquingKeysWith: { first, _ in first })
                guard let length = Int(headers["content-length"] ?? "0"), (0...most).contains(length) else { return nil }
                let body = data[end.upperBound...]
                if body.count >= length { return Request(line: line, headers: headers, body: Data(body.prefix(length))) }
            }
            if ended { return nil }
        }
        return nil
    }
}
