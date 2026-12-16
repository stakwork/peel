import Foundation
import Testing
@testable import PeelAgent
@testable import PeelCore
@testable import PeelTestSupport

@MainActor
struct ProtocolSidecarManagerTests {
    @MainActor
    final class FakeSidecar: ManagedProtocolSidecar {
        let serverToReturn: ProtocolSidecarServer
        private(set) var currentServer: ProtocolSidecarServer?
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var stopAndWipeCount = 0

        init(port: Int, token: String) {
            self.serverToReturn = ProtocolSidecarServer(
                base: URL(string: "http://127.0.0.1:\(port)")!,
                token: token
            )
        }

        func startSidecar() async throws -> ProtocolSidecarServer {
            startCount += 1
            currentServer = serverToReturn
            return serverToReturn
        }

        func stopSidecar(quietly: Bool) {
            stopCount += 1
            currentServer = nil
        }

        func stopAndWipeSidecar() throws {
            stopAndWipeCount += 1
            currentServer = nil
        }
    }

    @Test func sidecarsNeverInstantiateOrStartWhenDisabled() async throws {
        var signalFactoryCalls = 0
        var nostrFactoryCalls = 0

        let manager = ProtocolSidecarManager(entries: [
            .signal: .init(factory: {
                signalFactoryCalls += 1
                return FakeSidecar(port: 8095, token: "sig-tok")
            }),
            .nostr: .init(factory: {
                nostrFactoryCalls += 1
                return FakeSidecar(port: 8096, token: "nos-tok")
            }),
        ])

        #expect(try await manager.startIfEnabled(.signal, enabled: .empty) == nil)
        #expect(try await manager.startIfEnabled(.nostr, enabled: .empty) == nil)
        try await manager.reconcile(enabled: .empty)

        #expect(signalFactoryCalls == 0)
        #expect(nostrFactoryCalls == 0)
        #expect(manager.runningProtocols.isEmpty)
    }

    @Test func lazyStartAndStopWipeLifecycle() async throws {
        var signalFactoryCalls = 0
        var nostrFactoryCalls = 0
        var signalDiskWipes = 0
        let signalSidecar = FakeSidecar(port: 8095, token: "sig-tok")
        let nostrSidecar = FakeSidecar(port: 8096, token: "nos-tok")

        let manager = ProtocolSidecarManager(entries: [
            .signal: .init(
                factory: {
                    signalFactoryCalls += 1
                    return signalSidecar
                },
                wipeOnDisk: { signalDiskWipes += 1 }
            ),
            .nostr: .init(factory: {
                nostrFactoryCalls += 1
                return nostrSidecar
            }),
        ])

        // Enable Signal only.
        let signalOnly = EnabledProtocols(protocols: [.signal], updatedAt: 1)
        try await manager.reconcile(enabled: signalOnly)
        #expect(signalFactoryCalls == 1)
        #expect(nostrFactoryCalls == 0)
        #expect(manager.runningProtocols == [.signal])
        #expect(signalSidecar.startCount == 1)

        // Add Nostr while Signal stays running (Signal not restarted).
        let both = EnabledProtocols(protocols: [.signal, .nostr], updatedAt: 2)
        try await manager.reconcile(enabled: both)
        #expect(signalFactoryCalls == 1)
        #expect(nostrFactoryCalls == 1)
        #expect(manager.runningProtocols == [.signal, .nostr])
        #expect(signalSidecar.startCount == 1)
        #expect(nostrSidecar.startCount == 1)

        // Remove Signal → stops and wipes Signal, leaves Nostr running.
        let nostrOnly = EnabledProtocols(protocols: [.nostr], updatedAt: 3)
        try await manager.reconcile(enabled: nostrOnly)
        #expect(manager.runningProtocols == [.nostr])
        #expect(signalSidecar.stopAndWipeCount == 1)
        #expect(nostrSidecar.stopAndWipeCount == 0)

        // Explicit wipe on an already-stopped protocol cleans residual disk data.
        try manager.stopAndWipe(.signal)
        #expect(signalDiskWipes == 1)

        // App quit (`stopAll`) stops Nostr without wiping its data.
        manager.stopAll()
        #expect(manager.runningProtocols.isEmpty)
        #expect(nostrSidecar.stopCount == 1)
        #expect(nostrSidecar.stopAndWipeCount == 0)
    }

    @Test func sidecarServerNeverPrintsItsToken() {
        let server = ProtocolSidecarServer(base: URL(string: "http://127.0.0.1:8095")!, token: "super-secret-sidecar-token")
        var dumped = ""
        dump(server, to: &dumped)
        for text in [String(describing: server), String(reflecting: server), dumped] {
            #expect(!text.contains("super-secret-sidecar-token"))
        }
    }

    // MARK: - Peel Home Docker Compose Profiles & gate.sh / setup.sh Gating

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    @Test func peelHomeComposePutsSignalAndNostrBehindProfiles() throws {
        let compose = try String(contentsOf: repoRoot().appending(path: "home/docker-compose.yml"), encoding: .utf8)
        let lines = compose.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)

        // Parse top-level service blocks under `services:`.
        var blocks: [String: [String]] = [:]
        var current: String?
        var inServices = false
        for line in lines {
            if line == "services:" { inServices = true; continue }
            guard inServices else { continue }
            if !line.hasPrefix(" ") && !line.isEmpty && !line.hasPrefix("#") { break }
            if line.hasPrefix("  ") && !line.hasPrefix("    ") && line.trimmingCharacters(in: .whitespaces).hasSuffix(":") {
                let name = line.trimmingCharacters(in: .whitespaces).dropLast()
                current = String(name)
                blocks[String(name)] = []
            } else if let current {
                blocks[current, default: []].append(line)
            }
        }

        // Core services have no `profiles:` so `docker compose up -d` starts them by default.
        for core in ["setup", "strut", "bridge", "peer"] {
            let block = try #require(blocks[core], "missing core service \(core)")
            #expect(!block.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("profiles:") }, "\(core) must start by default")
        }

        // Optional messaging services are gated behind explicit profiles.
        let signalBlock = try #require(blocks["signal"])
        #expect(signalBlock.contains { $0.contains("profiles:") && $0.contains("signal") })

        let nostrBlock = try #require(blocks["nostr"])
        #expect(nostrBlock.contains { $0.contains("profiles:") && $0.contains("nostr") })
    }

    @Test func peelHomeCaddyfileReturns503WhenProtocolContainerIsOff() throws {
        let caddy = try String(contentsOf: repoRoot().appending(path: "home/Caddyfile"), encoding: .utf8)
        #expect(caddy.contains("handle_errors"))
        #expect(caddy.contains("protocol_not_enabled"))
        #expect(caddy.contains("protocol not enabled on Peel Home"))
        #expect(caddy.contains("503"))
    }

    @Test func peelHomeGateAndSetupScriptsGateOptionalProtocolsByDefault() throws {
        let homeDir = repoRoot().appending(path: "home")
        let gateScript = homeDir.appending(path: "gate.sh").path
        let setupScript = homeDir.appending(path: "setup.sh").path

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "peel-home-gate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Seed minimal strut host.env and moved env files for signal and nostr.
        try FileManager.default.createDirectory(at: tempDir.appending(path: "env/strut"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appending(path: "env/signal"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appending(path: "env/nostr"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir.appending(path: "gate"), withIntermediateDirectories: true)

        try "STRUT_API_KEY='test-key'\n".write(to: tempDir.appending(path: "env/strut/host.env"), atomically: true, encoding: .utf8)
        try "STRUT_API_KEY='test-key'\n".write(to: tempDir.appending(path: "env/signal/host.env"), atomically: true, encoding: .utf8)
        try "".write(to: tempDir.appending(path: "env/signal/signal.env"), atomically: true, encoding: .utf8)
        try "STRUT_API_KEY='test-key'\n".write(to: tempDir.appending(path: "env/nostr/host.env"), atomically: true, encoding: .utf8)
        try "".write(to: tempDir.appending(path: "env/nostr/nostr.env"), atomically: true, encoding: .utf8)

        func runSh(_ script: String, _ args: [String], extraEnv: [String: String] = [:]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(filePath: "/bin/sh")
            process.arguments = [script] + args
            var env = ["PATH": "/usr/bin:/bin", "PEEL_DATA_DIR": tempDir.path, "PEEL_GATE_SCRIPT": gateScript]
            for (k, v) in extraEnv { env[k] = v }
            process.environment = env
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        // Off by default even with env files present.
        #expect(try runSh(gateScript, ["check", "signal"]) != 0)
        #expect(try runSh(gateScript, ["check", "nostr"]) != 0)

        // Enabling signal via setup.sh turns only signal on.
        #expect(try runSh(setupScript, ["enable", "signal"]) == 0)
        #expect(try runSh(gateScript, ["check", "signal"]) == 0)
        #expect(try runSh(gateScript, ["check", "nostr"]) != 0)

        // Disabling signal turns it back off.
        #expect(try runSh(setupScript, ["disable", "signal"]) == 0)
        #expect(try runSh(gateScript, ["check", "signal"]) != 0)

        // Explicit env override also enables the corresponding protocol.
        #expect(try runSh(gateScript, ["check", "nostr"], extraEnv: ["NOSTR_ENABLED": "1"]) == 0)
        #expect(try runSh(gateScript, ["check", "signal"], extraEnv: ["NOSTR_ENABLED": "1"]) != 0)
    }
}
