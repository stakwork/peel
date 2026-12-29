import CryptoKit
import Foundation
import os
import Testing
@testable import PeelAgent
import PeelCore
@testable import PeelTestSupport

/// The person's own server: the code it gives, this Mac's key for it, and the
/// tunnel's process (what it carries is tested in Tunnel/src/tests.rs).
@MainActor
struct ServerTests {
    private static let peer = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()

    private static func code(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> String {
        var wire: [String: Any] = [
            "url": "http://10.77.0.1:8080", "token": "tok-en_1", "server": "node-1", "key": String(repeating: "ab", count: 32),
            "tunnel": ["address": "10.77.0.2", "peer": peer, "endpoint": "ln.example.com:51820"],
        ]
        change(&wire)
        return "srun1_" + (try JSONSerialization.data(withJSONObject: wire)).base64EncodedString()
            .replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    /// What a code for strut says; its fields come in any order.
    private static func wire(_ code: String) throws -> [String: String]? {
        var text = String(code.dropFirst(ServerCode.prefix.count)).replacing("-", with: "+").replacing("_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        return try JSONSerialization.jsonObject(with: #require(Data(base64Encoded: text))) as? [String: String]
    }

    @Test func aCodeIsReadAndStrutGetsItAtThisMacsPort() throws {
        let text = try Self.code()
        let code = try #require(ServerCode(text))
        #expect(code.server == "node-1" && code.door == "10.77.0.1:8080" && code.endpoint == "ln.example.com:51820")
        // As a terminal breaks it.
        #expect(ServerCode(" " + text.prefix(40) + "\n  " + text.dropFirst(40) + "\n") == code)

        #expect(try Self.wire(code.forStrut(port: 4321)) == ["url": "http://127.0.0.1:4321", "token": "tok-en_1", "server": "node-1", "key": String(repeating: "ab", count: 32)])
    }

    /// What it says of approving is Peel's alone: strut never gets it.
    @Test func aCodeCanSayWhatThisMacMayApprove() throws {
        #expect(try #require(ServerCode(Self.code())).approval == nil)
        // As long as a real one: a permission is a few thousand characters.
        let text = #"{"permission":""# + String(repeating: "a", count: 6000) + #"","trust":{}}"#
        let code = try #require(ServerCode(try Self.code { $0["approval"] = text }))
        #expect(code.approval == text)
        #expect(try Self.wire(code.forStrut(port: 4321)) == Self.wire(#require(ServerCode(Self.code())).forStrut(port: 4321)))
    }

    /// Which app to take from the server: Peel's alone too.
    @Test func aCodeCanNameItsApp() throws {
        let plain = try #require(ServerCode(Self.code()))
        let code = try #require(ServerCode(Self.code { $0["app"] = String(repeating: "c4", count: 32) }))
        #expect(plain.app == nil && code.app == "sha256:" + String(repeating: "c4", count: 32))
        #expect(try Self.wire(code.forStrut(port: 4321)) == Self.wire(plain.forStrut(port: 4321)))
    }

    /// The server hands its app over for the code's token, and Peel reads no
    /// other app in it than the one the code names.
    @Test func onlyTheAppTheCodeNamesIsTaken() async throws {
        let store = try await RunStoreStub()
        defer { store.stub.stop() }
        let port = Int(store.stub.port), named = String(repeating: "c4", count: 32)
        let code = try #require(ServerCode(Self.code { ($0["token"], $0["app"]) = ("store-secret", named) }))
        await #expect(throws: (any Error).self) { try await ServerTunnel.app(code, port: port) }
        store.objects.withLock { $0["servers/node-1/app.zip"] = Data("the app".utf8) }
        #expect(try await ServerTunnel.app(code, port: port) == Data("the app".utf8))
        let stranger = try #require(ServerCode(Self.code { $0["app"] = named }))
        await #expect(throws: (any Error).self) { try await ServerTunnel.app(stranger, port: port) }

        let strut = try await HTTPStub { _, request in
            guard request.hasPrefix("POST /packages/import ") else { return (200, #"{"packages":[]}"#) }
            let digest = request.hasSuffix("the app") ? named : String(repeating: "00", count: 32)
            return (200, #"{"package":"acme/node","version":"1","digest":"sha256:\#(digest)"}"#)
        }
        defer { strut.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(strut.port)"))
        let client = AutomationsClient(server: try #require(MemoryServer(base: base, key: "k")))
        #expect(try await client.readApp(Data("the app".utf8), named: code.app).package == "acme/node")
        await #expect(throws: PeelError.self) { try await client.readApp(Data("another".utf8), named: code.app) }
        // A file the person picked is theirs to choose.
        #expect(try await client.readApp(Data("another".utf8)).package == "acme/node")
    }

    /// A second `key` in it could be read here one way and by strut another.
    @Test func aCodeThatSaysAThingTwiceIsNone() throws {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["address": "10.77.0.2", "peer": Self.peer, "endpoint": "a.example.com:1"]), as: UTF8.self)
        func code(_ more: String) -> ServerCode? {
            let text = #"{"key":"\#(String(repeating: "ab", count: 32))","server":"node-1","token":"t","url":"http://10.77.0.1:8080","tunnel":\#(json)\#(more)}"#
            return ServerCode("srun1_" + Data(text.utf8).base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: ""))
        }
        #expect(code("") != nil)
        for more in [#","key":"\#(String(repeating: "cd", count: 32))""#, #","k\u0065y":"\#(String(repeating: "cd", count: 32))""#, #","token":"t""#] {
            #expect(code(more) == nil, "\(more)")
        }
    }

    @Test func nothingElseIsACode() throws {
        let tunnel: [String: Any] = ["address": "10.77.0.2", "peer": Self.peer, "endpoint": "ln.example.com:51820"]
        func with(_ name: String, _ value: String) -> [String: Any] { tunnel.merging([name: value]) { $1 } }
        let bad = [
            "", "srun1_", "hello", String(try Self.code().dropLast(9)), String(try Self.code().dropFirst(6)),
            try Self.code { $0["tunnel"] = nil },
            try Self.code { $0["url"] = "https://example.com" },
            try Self.code { $0["url"] = "http://10.77.0.1:8080/path" },
            try Self.code { $0["url"] = "http://10.77.0.999:8080" },
            try Self.code { $0["url"] = "http://10.77.0.1:80800" },
            try Self.code { $0["url"] = "http://10.77.0.1:0" },
            try Self.code { $0["url"] = "http://0.0.0.0:8080" },
            try Self.code { $0["url"] = "http://10.77.0.2:8080" },
            try Self.code { $0["tunnel"] = with("address", "224.0.0.1") },
            try Self.code { $0["tunnel"] = with("address", "255.255.255.255") },
            try Self.code { $0["tunnel"] = with("address", "127.0.0.1") },
            try Self.code { $0["tunnel"] = with("endpoint", "ln.example.com:0") },
            // The tunnel takes none of these, however a Mac reads them.
            try Self.code { $0["tunnel"] = with("address", "10.77.0.02") },
            try Self.code { $0["url"] = "http://10.77.0.01:8080" },
            try Self.code { $0["url"] = "http://10.77.0.1:08080" },
            try Self.code { $0["tunnel"] = with("peer", String(repeating: "A", count: 42) + "B=") },
            try Self.code { $0["token"] = "a\r\nb" },
            try Self.code { $0["server"] = "Node <b>" },
            try Self.code { $0["key"] = "abcd" },
            try Self.code { $0["app"] = "abcd" },
            try Self.code { $0["app"] = String(repeating: "C4", count: 32) },
            try Self.code { $0["tunnel"] = with("address", "nowhere") },
            try Self.code { $0["tunnel"] = with("peer", "AAAA") },
            try Self.code { $0["tunnel"] = with("endpoint", "ln.example.com") },
            try Self.code { $0["tunnel"] = with("endpoint", "ln.example.com:99999") },
        ]
        for text in bad { #expect(ServerCode(text) == nil, "\(text)") }
    }

    @Test func thisMacsKeyStaysTheSameUntilItIsForgotten() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "peel-server-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let item = FileItem(file: file)
        #expect(try KeptServer.existing(in: item) == nil)
        let kept = try KeptServer.read(in: item)
        #expect(try KeptServer.read(in: item) == kept && Data(base64Encoded: kept.publicKey())?.count == 32)
        try kept.with(code: "a code").keep(in: item)
        #expect(try KeptServer.read(in: item).code == "a code" && KeptServer.read(in: item).publicKey() == kept.publicKey())
        // One that can't be read is not taken for none.
        try item.write(Data("?".utf8))
        #expect(throws: (any Error).self) { try KeptServer.existing(in: item) }
        try item.delete()
        #expect(try KeptServer.read(in: item).publicKey() != kept.publicKey())
    }

    /// The person sends one key, whichever server it is for: the next one's place starts with it.
    @Test func everyServerKnowsThisMacByOneKey() throws {
        let (first, second, locked) = (MemoryItem(), MemoryItem(), MemoryItem())
        #expect(try KeptServer.macKey(in: []) == nil)
        let made = try #require(try KeptServer.macKey(in: [first]))
        try made.with(code: "a code").keep(in: first)
        let next = try #require(try KeptServer.macKey(in: [second, first]))
        #expect(try next.publicKey() == made.publicKey() && next.code == nil)
        #expect(second.value == nil)
        // One that holds no key is passed over; one that can't be read now may hold it.
        try second.write(Data("?".utf8))
        #expect(try KeptServer.macKey(in: [second, first])?.publicKey() == made.publicKey())
        locked.locked = true
        #expect(throws: (any Error).self) { try KeptServer.macKey(in: [locked, first]) }
    }

    /// strut gets a server's code for the one app that reaches it, never for
    /// all of them, and forgets the one an earlier Peel gave to every app.
    @Test func eachAppGetsItsOwnServerAndNoOther() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [(line: String, value: String?)]())
        let strut = try await HTTPStub { _, request in
            let parts = request.components(separatedBy: "\r\n\r\n"), line = parts[0].split(separator: " ").prefix(2).joined(separator: " ")
            if line == "GET /packages" {
                return (200, #"{"packages":[{"package":"acme/node","version":"1","digest":"sha256:01","secrets":["RUNNER_CONNECTION"]},{"package":"acme/notes","secrets":[]}]}"#)
            }
            let body = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: String]
            calls.withLock { $0.append((line, body?["value"])) }
            return line.contains("acme/gone") ? (404, #"{"error":"none"}"#) : (200, "{}")
        }
        defer { strut.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(strut.port)"))
        let client = AutomationsClient(server: try #require(MemoryServer(base: base, key: "k")))
        #expect(try await client.serverApps() == [ServerApp(package: "acme/node", version: "1", digest: "sha256:01")])
        let code = try #require(ServerCode(Self.code()))
        try await client.setServer(code, port: 4321, for: "acme/node")
        #expect(calls.withLock { $0.map(\.line) } == ["PUT /packages/acme/node/secrets/RUNNER_CONNECTION"])
        #expect(try Self.wire(#require(calls.withLock { $0.first?.value })) == Self.wire(code.forStrut(port: 4321)))
        calls.withLock { $0 = [] }
        try await client.forgetServers(["acme/gone"])
        let gone = Set(calls.withLock { $0.map(\.line) })
        #expect(gone.isSuperset(of: ["DELETE /secrets/RUNNER_CONNECTION", "DELETE /packages/acme/gone/secrets/RUNNER_CONNECTION",
                                     "DELETE /packages/acme/node/secrets/RUNNER_CONNECTION"]))
        #expect(!gone.contains { $0.contains("acme/notes") })
    }

    /// A Mac that wakes locked, its lid closed, can't read the code for now:
    /// Peel looks again, and gives up only what is no code.
    @Test func aCodeThatCantBeReadNowIsLookedForAgain() throws {
        let item = MemoryItem()
        func found() -> String {
            switch KeptServer.find(in: item) {
            case .nothing: "nothing"
            case .server(_, let code): code.server
            case .noCode: "no code"
            case .unread: "look again"
            }
        }
        #expect(found() == "nothing")
        // This Mac's key alone, before the person has a code.
        let key = try KeptServer.read(in: item)
        #expect(found() == "nothing")
        try key.with(code: Self.code()).keep(in: item)
        #expect(found() == "node-1")
        item.locked = true
        #expect(found() == "look again")
        item.locked = false
        #expect(found() == "node-1")
        for text in ["?", #"{"privateKey":"AAAA","code":"a code"}"#] {
            try item.write(Data(text.utf8))
            #expect(found() == "no code")
        }
    }

    /// Takes `port` on this Mac for a moment, as any program could.
    private static func listen(on port: Int) throws {
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
    }

    /// Where scripts/stage-tunnel.sh puts it.
    nonisolated private static let staged = (ProcessInfo.processInfo.environment["PEEL_TUNNEL_STAGE"].map { URL(filePath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Caches/dev.peel.build/tunnel")).appending(path: "peel-tunnel")

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: staged.path)))
    func theTunnelStartsWithItsServerAwayAndStops() async throws {
        let tunnel = try #require(ServerTunnel(executable: Self.staged))
        var ends = 0
        tunnel.onEnd = { ends += 1 }
        let file = FileManager.default.temporaryDirectory.appending(path: "peel-server-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        // Port 9 on this Mac: nobody there.
        let code = try #require(ServerCode(try Self.code { $0["tunnel"] = ["address": "10.77.0.2", "peer": Self.peer, "endpoint": "127.0.0.1:9"] }))
        let port = try await tunnel.start(KeptServer.read(in: FileItem(file: file)), code)
        #expect(await ServerTunnel.ask(code, port: port, within: 1) == .silent)
        // Retired, no one is told its port, and no other program gets it yet.
        tunnel.retire()
        #expect(tunnel.port == nil)
        #expect(throws: (any Error).self) { try Self.listen(on: port) }
        tunnel.stop()
        // Gone: its port takes nobody.
        await #expect(throws: (any Error).self) {
            try await Web.requestStrut("GET", URL(string: "http://127.0.0.1:\(port)/")!, limit: 100, what: "it", timeout: 2)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(ends == 0)
    }
}
