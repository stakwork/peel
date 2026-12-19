import Foundation
@testable import PeelTestSupport
import Synchronization
import Testing
@testable import PeelCore

@Suite("ServerAlertFilter")
struct ServerAlertFilterTests {
    private static func sampleEvent(
        origin: String = "https://strut.stakwork.stadeum.ai",
        id: String = "msg_01",
        dedupeKey: String? = nil,
        seq: Int64 = 1,
        kind: String = "alert",
        severity: String = "normal",
        title: String = "CI build green on main",
        summary: String? = "All checks passed",
        rawJSON: String = "{}",
        receivedAt: Date = Date(timeIntervalSince1970: 1_766_140_800)
    ) -> ServerEvent {
        ServerEvent(
            origin: origin,
            id: id,
            dedupeKey: dedupeKey,
            seq: seq,
            kind: kind,
            severity: severity,
            title: title,
            summary: summary,
            rawJSON: rawJSON,
            receivedAt: receivedAt
        )
    }

    final class StubRuleStore: ServerAlertRuleStore, @unchecked Sendable {
        var rulesToReturn: ServerAlertRules?
        var shouldThrowOnRead = false
        let recordedFeedback = Mutex<[(eventID: String, feedback: ServerEventFeedback, serverTitle: String?, note: String?)]>([])

        func readRules(serverTitle: String?, origin: String) async throws -> ServerAlertRules {
            if shouldThrowOnRead {
                throw PeelError("graph offline")
            }
            if let rulesToReturn { return rulesToReturn }
            return ServerAlertRules(
                serverConceptName: ServerAlertNaming.serverConceptName(serverTitle: serverTitle, origin: origin)
            )
        }

        func saveGlobalRules(_ docs: String) async throws -> ServerAlertConceptPage {
            ServerAlertConceptPage(refID: "global_1", name: ServerAlertNaming.serverAlertsName, docs: docs)
        }

        func saveServerRules(_ docs: String, serverTitle: String?, origin: String) async throws -> ServerAlertConceptPage {
            let name = ServerAlertNaming.serverConceptName(serverTitle: serverTitle, origin: origin)
            return ServerAlertConceptPage(refID: "server_1", name: name, docs: docs)
        }

        func appendRule(_ rule: String, serverTitle: String?, origin: String?) async throws -> ServerAlertConceptPage {
            let name = origin.map { ServerAlertNaming.serverConceptName(serverTitle: serverTitle, origin: $0) }
                ?? ServerAlertNaming.serverAlertsName
            return ServerAlertConceptPage(refID: "rule_1", name: name, docs: ServerAlertNaming.appendingRuleLine(rule, to: nil))
        }

        func recordFeedback(
            event: ServerEvent,
            feedback: ServerEventFeedback,
            serverTitle: String?,
            note: String?,
            at: Date
        ) async throws -> ServerAlertConceptPage {
            recordedFeedback.withLock {
                $0.append((event.id, feedback, serverTitle, note))
            }
            let name = ServerAlertNaming.serverConceptName(serverTitle: serverTitle, origin: event.origin)
            let line = ServerAlertNaming.formatFeedbackLine(event: event, feedback: feedback, note: note, at: at)
            return ServerAlertConceptPage(
                refID: "server_1",
                name: name,
                docs: ServerAlertNaming.appendingFeedbackLine(line, eventID: event.id, to: nil)
            )
        }
    }

    final class StubClassifier: ServerAlertClassifier, @unchecked Sendable {
        var result: ServerAlertEvaluation?
        var shouldThrow = false
        let callCount = Mutex(0)

        func classify(event: ServerEvent, serverTitle: String?, rules: ServerAlertRules) async throws -> ServerAlertEvaluation {
            callCount.withLock { $0 += 1 }
            if shouldThrow { throw PeelError("model offline") }
            return result ?? ServerAlertEvaluation(verdict: .digest, reason: "Stub verdict", usedModel: true)
        }
    }

    final class StubPromoter: ServerEventGraphPromoter, @unchecked Sendable {
        let calls = Mutex<[(id: String, interaction: ServerEventInteraction)]>([])
        func promote(event: ServerEvent, interaction: ServerEventInteraction, at: Date) async throws -> String {
            calls.withLock { $0.append((event.id, interaction)) }
            return "alert_ref_\(event.id)"
        }
    }

    @Test("Concept naming derives per-server alerts page names and formats deduplicated feedback")
    func namingAndFormatting() {
        #expect(ServerAlertNaming.serverConceptName(serverTitle: "Stakwork", origin: "https://strut.stakwork.stadeum.ai") == "stakwork alerts")
        #expect(ServerAlertNaming.serverConceptName(serverTitle: "Infosec Alerts", origin: "https://infosec.stadeum.ai") == "infosec alerts")
        #expect(ServerAlertNaming.serverConceptName(serverTitle: nil, origin: "https://strut.stakwork.stadeum.ai") == "stakwork alerts")
        #expect(ServerAlertNaming.serverConceptName(serverTitle: "  ", origin: "https://infosec.stadeum.ai/") == "infosec alerts")

        let event = Self.sampleEvent(id: "msg_42", kind: "run", severity: "normal", title: "Nightly CI green")
        let at = Date(timeIntervalSince1970: 1_766_140_800) // 2025-12-19
        let noisyLine = ServerAlertNaming.formatFeedbackLine(event: event, feedback: .noisy, note: "routine CI", at: at)
        #expect(noisyLine.contains("Show less like this (noisy)"))
        #expect(noisyLine.contains("\"Nightly CI green\""))
        #expect(noisyLine.contains("event: msg_42)"))
        #expect(noisyLine.contains("routine CI"))

        let docs1 = ServerAlertNaming.appendingFeedbackLine(noisyLine, eventID: "msg_42", to: "## Rules\n- Keep prod alerts loud")
        #expect(docs1.contains("## Rules"))
        #expect(docs1.contains("## Learned Feedback"))
        #expect(docs1.contains(noisyLine))

        // Re-recording feedback for the same event replaces the prior line instead of duplicating.
        let wantedLine = ServerAlertNaming.formatFeedbackLine(event: event, feedback: .wanted, at: at)
        let docs2 = ServerAlertNaming.appendingFeedbackLine(wantedLine, eventID: "msg_42", to: docs1)
        #expect(!docs2.contains("Show less like this (noisy)"))
        #expect(docs2.contains("Always alert me for this (wanted)"))
    }

    @Test("Deterministic evaluator handles resolved proposals, learned feedback, and mute-all rules without calling LLM")
    func deterministicRules() async {
        let store = StubRuleStore()
        let classifier = StubClassifier()
        let evaluator = LocalServerAlertEvaluator(ruleStore: store, classifier: classifier)

        // 1. Resolved proposal is silenced immediately.
        let resolvedRaw = """
        {"id":"p1","seq":1,"kind":"proposal","severity":"high","title":"Deploy prod","pointer":{"status":"approved"},"createdAt":"2026-12-19T10:00:00Z","updatedAt":"2026-12-19T10:01:00Z"}
        """
        let resolved = Self.sampleEvent(id: "p1", kind: "proposal", severity: "high", title: "Deploy prod", rawJSON: resolvedRaw)
        let r1 = await evaluator.evaluate(event: resolved, serverTitle: "stakwork")
        #expect(r1.verdict == .silent)
        #expect(r1.reason.contains("approved"))
        #expect(!r1.usedModel)
        #expect(classifier.callCount.withLock { $0 } == 0)

        // 2. Per-server learned feedback overrides global feedback.
        store.rulesToReturn = ServerAlertRules(
            globalPage: ServerAlertConceptPage(
                refID: "g1",
                name: "Server Alerts",
                docs: "## Learned Feedback\n- [2026-12-19] Show less like this (noisy): \"Prod deploy waiting\" (kind: proposal, severity: high, event: other)"
            ),
            serverPage: ServerAlertConceptPage(
                refID: "s1",
                name: "stakwork alerts",
                docs: "## Learned Feedback\n- [2026-12-19] Always alert me for this (wanted): \"Prod deploy waiting\" (kind: proposal, severity: high, event: p2)"
            ),
            serverConceptName: "stakwork alerts"
        )
        let wantedEvent = Self.sampleEvent(id: "p2", kind: "proposal", severity: "high", title: "Prod deploy waiting")
        let r2 = await evaluator.evaluate(event: wantedEvent, serverTitle: "stakwork")
        #expect(r2.verdict == .alert)
        #expect(r2.reason.contains("wanted"))
        #expect(classifier.callCount.withLock { $0 } == 0)

        // 3. Explicit mute-all rule silences everything on that server.
        store.rulesToReturn = ServerAlertRules(
            serverPage: ServerAlertConceptPage(
                refID: "s2",
                name: "dev alerts",
                docs: "## Rules\n- Mute all notifications from dev"
            ),
            serverConceptName: "dev alerts"
        )
        let devEvent = Self.sampleEvent(origin: "https://dev.stadeum.ai", id: "d1", kind: "alert", severity: "high", title: "Build failed")
        let r3 = await evaluator.evaluate(event: devEvent, serverTitle: "dev")
        #expect(r3.verdict == .silent)
        #expect(r3.reason.contains("Muted"))
        #expect(classifier.callCount.withLock { $0 } == 0)
    }

    @Test("Model-backed classifier evaluates plain-English rules and falls back safely when offline")
    func modelClassificationAndOfflineFallback() async {
        let store = StubRuleStore()
        store.rulesToReturn = ServerAlertRules(
            globalPage: ServerAlertConceptPage(
                refID: "g1",
                name: "Server Alerts",
                docs: "## Rules\n- Ignore routine CI green messages\n- Wake me immediately for security incidents"
            ),
            serverConceptName: "stakwork alerts"
        )

        let classifier = StubClassifier()
        classifier.result = ServerAlertEvaluation(verdict: .silent, reason: "Routine CI green message ignored by rule", usedModel: true)
        let evaluator = LocalServerAlertEvaluator(ruleStore: store, classifier: classifier)

        let ciEvent = Self.sampleEvent(id: "ci_1", kind: "run", severity: "normal", title: "CI green on main")
        let classified = await evaluator.evaluate(event: ciEvent, serverTitle: "stakwork")
        #expect(classified.verdict == .silent)
        #expect(classified.usedModel)
        #expect(classifier.callCount.withLock { $0 } == 1)

        // When classifier fails (offline / no model), falls back safely without returning .pending.
        classifier.shouldThrow = true
        let urgentEvent = Self.sampleEvent(id: "sec_1", kind: "alert", severity: "urgent", title: "Critical vulnerability")
        let fallbackUrgent = await evaluator.evaluate(event: urgentEvent, serverTitle: "stakwork")
        #expect(fallbackUrgent.verdict == .urgent)
        #expect(!fallbackUrgent.usedModel)

        // When rule store itself is unreachable (offline), default severity/kind fallback still works.
        store.shouldThrowOnRead = true
        let infoEvent = Self.sampleEvent(id: "info_1", kind: "system", severity: "info", title: "Heartbeat")
        let fallbackInfo = await evaluator.evaluate(event: infoEvent, serverTitle: "stakwork")
        #expect(fallbackInfo.verdict == .silent)
        #expect(!fallbackInfo.usedModel)
    }

    @Test("ServerInboxWatcher evaluates fresh events into SQLite verdicts without deleting rows and trains Concepts on feedback")
    func watcherEvaluationAndFeedbackTraining() async throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let boxURL = URL(string: "https://strut.stakwork.stadeum.ai")!
        let now = Date(timeIntervalSince1970: 1_766_140_800)
        let box = BoxLink(
            url: boxURL,
            actor: "paul",
            name: "Paul",
            token: "tok",
            exp: now.addingTimeInterval(3600),
            linkedAt: now,
            renewedAt: now
        )

        let store = StubRuleStore()
        store.rulesToReturn = ServerAlertRules(
            globalPage: ServerAlertConceptPage(refID: "g1", name: "Server Alerts", docs: "## Rules\n- Silence routine CI"),
            serverConceptName: "stakwork alerts"
        )
        let classifier = StubClassifier()
        classifier.result = ServerAlertEvaluation(verdict: .silent, reason: "Matches routine CI rule", usedModel: true)
        let evaluator = LocalServerAlertEvaluator(ruleStore: store, classifier: classifier)
        let promoter = StubPromoter()

        let seenVerdicts = Mutex<[(String, ServerEventVerdict)]>([])
        let watcher = ServerInboxWatcher(
            storage: storage,
            promoter: promoter,
            ruleStore: store,
            evaluator: evaluator,
            onEvent: { result in
                seenVerdicts.withLock { $0.append((result.event.id, result.event.verdict)) }
            }
        )

        let frame = Data("""
        {
          "event": "inbox.message",
          "message": {
            "id": "msg_eval_1",
            "origin": "https://strut.stakwork.stadeum.ai",
            "seq": 10,
            "kind": "run",
            "severity": "normal",
            "title": "Routine CI green",
            "createdAt": "2026-12-19T12:00:00Z",
            "updatedAt": "2026-12-19T12:00:00Z"
          }
        }
        """.utf8)

        let result = try await watcher.handleRoomFrame(frame, box: box, caughtUp: true)
        #expect(result?.event.verdict == .silent)
        #expect(result?.event.verdictReason == "Matches routine CI rule")
        #expect(seenVerdicts.withLock { $0 }.first?.1 == .silent)

        // Raw row is preserved in SQLite even when silently filtered.
        let stored = try storage.serverEvent(origin: boxURL.absoluteString, id: "msg_eval_1")
        #expect(stored != nil)
        #expect(stored?.verdict == .silent)
        #expect(stored?.verdictReason == "Matches routine CI rule")

        // Recording `.noisy` feedback promotes to graph AND appends to Personal -> Server Alerts Concept store.
        let afterNoisy = try await watcher.recordInteraction(
            origin: boxURL.absoluteString,
            id: "msg_eval_1",
            interaction: .noisy,
            note: "never show routine CI",
            serverTitle: "stakwork"
        )
        #expect(afterNoisy?.graphRefID == "alert_ref_msg_eval_1")
        #expect(afterNoisy?.userFeedback == .noisy)
        let feedbacks = store.recordedFeedback.withLock { $0 }
        #expect(feedbacks.count == 1)
        #expect(feedbacks[0].eventID == "msg_eval_1")
        #expect(feedbacks[0].feedback == .noisy)
        #expect(feedbacks[0].serverTitle == "stakwork")
        #expect(feedbacks[0].note == "never show routine CI")

        // Recording non-feedback interaction (`.opened`) promotes without appending feedback.
        _ = try await watcher.recordInteraction(
            origin: boxURL.absoluteString,
            id: "msg_eval_1",
            interaction: .opened,
            serverTitle: "stakwork"
        )
        #expect(store.recordedFeedback.withLock { $0 }.count == 1)
        #expect(promoter.calls.withLock { $0 }.count == 2)
    }
}
