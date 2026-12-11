import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore
@testable import PeelTestSupport

@MainActor
struct SignalSidecarTests {
    @Test func relayEnvironmentIsCleanAndLoopbackOnly() {
        let data = URL(filePath: "/tmp/peel-signal")
        let env = SignalSidecar.relayEnvironment(
            [
                "PATH": "/usr/bin",
                "HOME": "/Users/x",
                "TMPDIR": "/tmp/x/",
                "DYLD_INSERT_LIBRARIES": "/evil.dylib",
                "ANTHROPIC_API_KEY": "secret-key",
                "SIGNAL_RELAY_HOST": "0.0.0.0",
            ],
            data: data,
            cliPort: 7583,
            relayPort: 8095,
            token: "loopback-token",
            deviceName: "Peel Mac",
            storageKey: "0123456789abcdef"
        )
        #expect(env == [
            "TMPDIR": "/tmp/x/",
            "SIGNAL_DATA_DIR": "/tmp/peel-signal",
            "SIGNAL_CLI_HOST": "127.0.0.1",
            "SIGNAL_CLI_PORT": "7583",
            "SIGNAL_CLI_ATTACHMENTS_DIR": "/tmp/peel-signal/signal-cli/attachments",
            "SIGNAL_RELAY_HOST": "127.0.0.1",
            "SIGNAL_RELAY_PORT": "8095",
            "SIGNAL_RELAY_TOKEN": "loopback-token",
            "SIGNAL_DEVICE_NAME": "Peel Mac",
            "SIGNAL_EXIT_ON_STDIN_EOF": "1",
            "SIGNAL_STORAGE_KEY": "0123456789abcdef",
        ])
    }

    @Test func cliEnvironmentDropsSecretsAndDyld() {
        let env = SignalSidecar.cliEnvironment([
            "PATH": "/usr/bin",
            "HOME": "/Users/x",
            "TMPDIR": "/tmp/x/",
            "JAVA_HOME": "/Library/Java/Home",
            "DYLD_INSERT_LIBRARIES": "/evil.dylib",
            "ANTHROPIC_API_KEY": "secret",
        ])
        #expect(env == [
            "PATH": "/usr/bin",
            "HOME": "/Users/x",
            "TMPDIR": "/tmp/x/",
            "JAVA_HOME": "/Library/Java/Home",
        ])
    }

    @Test func listeningLineMatchesOnlyExpectedLoopbackPort() {
        #expect(SignalSidecar.isListeningLine(#"{"event":"listening","host":"127.0.0.1","port":8095}"#, port: 8095))
        #expect(!SignalSidecar.isListeningLine(#"{"event":"listening","host":"127.0.0.1","port":8096}"#, port: 8095))
        #expect(!SignalSidecar.isListeningLine(#"{"event":"listening","host":"0.0.0.0","port":8095}"#, port: 8095))
        #expect(!SignalSidecar.isListeningLine("not json", port: 8095))
    }

    @Test func serverNeverPrintsItsToken() {
        let server = SignalSidecar.Server(base: URL(string: "http://127.0.0.1:8095")!, token: "super-secret-loopback-token")
        var dumped = ""
        dump(server, to: &dumped)
        for text in [String(describing: server), String(reflecting: server), dumped] {
            #expect(!text.contains("super-secret-loopback-token"))
        }
    }

    @Test func strutMoveFoldersIncludesSignalSidecarWhenPresent() {
        let root = URL(filePath: "/tmp/peel-move-test")
        let key = FileItem(file: root.appending(path: "key"))
        let envFile = root.appending(path: "move.env")

        let withoutSignal = HomeParts(strut: root.appending(path: "Strut"), bridge: root.appending(path: "Bridge"), secretKey: key)
        #expect(!StrutMove.folders(withoutSignal, envFile: envFile).contains { $0.hasPrefix("signal=") })

        let withSignal = HomeParts(
            strut: root.appending(path: "Strut"),
            bridge: root.appending(path: "Bridge"),
            signal: root.appending(path: "Signal"),
            secretKey: key
        )
        let args = StrutMove.folders(withSignal, envFile: envFile)
        #expect(args.contains("signal=/tmp/peel-move-test/Signal"))
    }
}
