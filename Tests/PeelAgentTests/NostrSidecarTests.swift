import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore
@testable import PeelTestSupport

@MainActor
struct NostrSidecarTests {
    @Test func relayEnvironmentIsCleanAndLoopbackOnly() {
        let data = URL(filePath: "/tmp/peel-nostr")
        let env = NostrSidecar.relayEnvironment(
            [
                "PATH": "/usr/bin",
                "HOME": "/Users/x",
                "TMPDIR": "/tmp/x/",
                "DYLD_INSERT_LIBRARIES": "/evil.dylib",
                "ANTHROPIC_API_KEY": "secret-key",
                "NOSTR_RELAY_HOST": "0.0.0.0",
            ],
            data: data,
            relayPort: 8096,
            token: "loopback-token",
            storageKey: "0123456789abcdef"
        )
        #expect(env == [
            "TMPDIR": "/tmp/x/",
            "NOSTR_DATA_DIR": "/tmp/peel-nostr",
            "NOSTR_RELAY_HOST": "127.0.0.1",
            "NOSTR_RELAY_PORT": "8096",
            "NOSTR_RELAY_TOKEN": "loopback-token",
            "NOSTR_EXIT_ON_STDIN_EOF": "1",
            "NOSTR_STORAGE_KEY": "0123456789abcdef",
        ])
    }

    @Test func listeningLineMatchesOnlyExpectedLoopbackPort() {
        #expect(NostrSidecar.isListeningLine(#"{"event":"listening","host":"127.0.0.1","port":8096}"#, port: 8096))
        #expect(!NostrSidecar.isListeningLine(#"{"event":"listening","host":"127.0.0.1","port":8095}"#, port: 8096))
        #expect(!NostrSidecar.isListeningLine(#"{"event":"listening","host":"0.0.0.0","port":8096}"#, port: 8096))
        #expect(!NostrSidecar.isListeningLine("not json", port: 8096))
    }

    @Test func serverNeverPrintsItsToken() {
        let server = NostrSidecar.Server(base: URL(string: "http://127.0.0.1:8096")!, token: "super-secret-nostr-token")
        var dumped = ""
        dump(server, to: &dumped)
        for text in [String(describing: server), String(reflecting: server), dumped] {
            #expect(!text.contains("super-secret-nostr-token"))
        }
    }

    @Test func strutMoveFoldersIncludesNostrSidecarWhenPresent() {
        let root = URL(filePath: "/tmp/peel-move-test")
        let key = FileItem(file: root.appending(path: "key"))
        let envFile = root.appending(path: "move.env")

        let withoutNostr = HomeParts(strut: root.appending(path: "Strut"), bridge: root.appending(path: "Bridge"), secretKey: key)
        #expect(!StrutMove.folders(withoutNostr, envFile: envFile).contains { $0.hasPrefix("nostr=") })

        let withNostr = HomeParts(
            strut: root.appending(path: "Strut"),
            bridge: root.appending(path: "Bridge"),
            signal: root.appending(path: "Signal"),
            nostr: root.appending(path: "Nostr"),
            secretKey: key
        )
        let args = StrutMove.folders(withNostr, envFile: envFile)
        #expect(args.contains("signal=/tmp/peel-move-test/Signal"))
        #expect(args.contains("nostr=/tmp/peel-move-test/Nostr"))
    }
}
