import Foundation
import Testing
@testable import PeelCore
@testable import PeelTestSupport

/// A strut proposal as Peel reads it (`ProposalRecord`, `ProposalCard`):
/// each status, strut's card as #404 writes it, a record from before it,
/// the words cleaned, the store, and a box's strut asked with the
/// person's token.
struct ProposalTests {
    /// A record as strut writes one (`src/proposals.ts`), with `fields` in place.
    static func json(_ fields: String) -> Data {
        Data("""
        {"id":"p3f9aKq2xy","step":"package/install","input":{"package":"acme/linear"},
         "rationale":"You asked for Linear.","title":"Install the package acme/linear",
         "summary":"acme/linear 1.0.0 (MIT) from acme — key abcdefgh…uvwxyz, listed by the index main.\\nIt brings 1 app (A), 2 workflows, 1 step — TypeScript that runs inside this strut.\\nIt needs the secret LINEAR_KEY.",
         "card":{"v":1,"title":"Install the package acme/linear",
                 "fields":[{"label":"Version and license","value":"1.0.0 (MIT)"},{"label":"Publisher key","value":"abcdefgh…uvwxyz","kind":"code"},
                           {"label":"Needs","value":"LINEAR_KEY"},{"label":"Runs code","value":"Yes: its own TypeScript","danger":true},
                           {"label":"Docs","value":"[a page]","kind":"markdown"},{"label":"Odd","value":"?","kind":"hologram","extra":1},
                           {"label":"no value"},"not an object"],
                 "actions":{"accept":"Install","reject":"Don't install"},"full":true,"unknown":"ignored"},
         "createdAt":"2026-10-31T10:00:00.000Z",
         "by":{"workflow":"orchestrator","runId":"r1","path":"orchestrator/agent/t3","actor":"tom","principal":"peel"},
         \(fields)
         "unknown":{"deep":true}}
        """.utf8)
    }

    @Test func strutsRecordIsReadWithItsCardAndEachStatus() throws {
        let pending = try ProposalRecord(strut: Self.json(#""status":"pending","#))
        #expect(pending.id == "p3f9aKq2xy" && pending.step == "package/install" && pending.status == .pending && pending.isOpen)
        #expect(pending.title == "Install the package acme/linear" && pending.rationale == "You asked for Linear.")
        #expect(pending.summary?.hasPrefix("acme/linear 1.0.0 (MIT) from acme") == true && pending.summary?.contains("\n") == true)
        #expect(pending.by == .init(workflow: "orchestrator", runId: "r1", actor: "tom"))
        #expect(pending.createdAt == Date(iso8601: "2026-10-31T10:00:00Z"))
        #expect(pending.input == .object(["package": .string("acme/linear")]) && !pending.inputCut)
        let card = try #require(pending.card)
        #expect(card.title == "Install the package acme/linear" && card.accept == "Install" && card.reject == "Don't install" && card.full)
        // Fields that are a label and a value, in order; a kind not known reads as text; extras ignored.
        #expect(card.fields.map(\.label) == ["Version and license", "Publisher key", "Needs", "Runs code", "Docs", "Odd"])
        #expect(card.fields.map(\.kind) == [.text, .code, .text, .text, .markdown, .text])
        #expect(card.fields.map(\.danger) == [false, false, false, true, false, false] && card.hasDanger)
        #expect(pending.shownCard == card)

        let accepted = try ProposalRecord(strut: Self.json(#""status":"accepted","decision":{"action":"accept","by":"tom","at":"2026-10-31T10:05:00Z"},"#))
        #expect(accepted.status == .accepted && accepted.isOpen && accepted.decision == .init(accepted: true, by: "tom", at: Date(iso8601: "2026-10-31T10:05:00Z")))
        let applied = try ProposalRecord(strut: Self.json(#""status":"applied","decision":{"action":"accept","at":"2026-10-31T10:05:00Z"},"result":{"output":{"installed":true},"cost":0.01,"at":"2026-10-31T10:05:03Z"},"#))
        #expect(applied.status == .applied && applied.status.isFinal && applied.result == .init(error: nil, at: Date(iso8601: "2026-10-31T10:05:03Z")))
        let rejected = try ProposalRecord(strut: Self.json(#""status":"rejected","decision":{"action":"reject","reason":"Not now"},"#))
        #expect(rejected.status == .rejected && rejected.decision?.accepted == false && rejected.decision?.reason == "Not now")
        let failed = try ProposalRecord(strut: Self.json(#""status":"failed","decision":{"action":"accept","at":"2026-10-31T10:05:00Z"},"result":{"error":"The index did not answer.","at":"2026-10-31T10:05:03Z"},"#))
        #expect(failed.status == .failed && failed.result?.error == "The index did not answer.")
        // A status Peel does not know, or no id or step: refused, never guessed.
        #expect(throws: PeelError.self) { try ProposalRecord(strut: Self.json(#""status":"withdrawn","#)) }
        #expect(throws: PeelError.self) { try ProposalRecord(strut: Data(#"{"id":"p3f9aKq2xy","status":"pending","by":{}}"#.utf8)) }
        #expect(throws: PeelError.self) { try ProposalRecord(strut: Data(#"{"id":"../x","step":"x","status":"pending","by":{}}"#.utf8)) }
        #expect(throws: PeelError.self) { try ProposalRecord(strut: Data("[]".utf8)) }
        #expect(ProposalRecord.isID("p3f9aKq2xy") && !ProposalRecord.isID("p3f9aKq2xy\n") && !ProposalRecord.isID("../x") && !ProposalRecord.isID(""))
        // No `by`: read, and no one's (no actor to match a person token).
        let orphan = try ProposalRecord(strut: Data(#"{"id":"p3f9aKq2xy","step":"x","status":"pending"}"#.utf8))
        #expect(orphan.by == .init(workflow: "", runId: "", actor: nil) && orphan.title == "x")
    }

    /// A record from before strut#404 has no card: one is built from the
    /// title, the summary and the input as strut builds a generic one, a
    /// value over the cap cut with strut's marker and `full` false; a card
    /// of another version is as none.
    @Test func aRecordWithoutACardIsDrawnFromItsInput() throws {
        let long = String(repeating: "x", count: 700)
        let record = try ProposalRecord(strut: Data("""
        {"id":"old-record-1","step":"graph/create-node","status":"pending","by":{"workflow":"orchestrator","runId":"r1"},
         "title":"Create a node in the strut knowledge graph.","summary":"S",
         "input":{"node_type":"Concept","node_data":{"name":"Rate limits","docs":"\(long)"},"count":3,"flag":true,"nothing":null}}
        """.utf8))
        #expect(record.card == nil)
        let card = record.shownCard
        #expect(card.title == record.title && card.summary == "S" && card.accept == "Accept" && card.reject == "Reject")
        #expect(card.fields.map(\.label) == ["count", "flag", "node_data", "node_type"])
        #expect(card.fields.map(\.kind) == [.code, .code, .code, .text])
        #expect(card.fields[3].value == "Concept" && card.fields[0].value == "3")
        #expect(card.fields[2].value.hasSuffix(ProposalCard.cutMarker) && card.fields[2].value.count <= ProposalCard.maxValue)
        #expect(!card.full)
        #expect(record.inputText?.contains("\"name\" : \"Rate limits\"") == true)

        let small = ProposalCard.generic(title: "T", summary: nil, input: .object(["a": .string("hi")]))
        #expect(small.fields == [.init(label: "a", value: "hi")] && small.full)
        let many = ProposalCard.generic(title: "T", summary: nil, input: .object(Dictionary(uniqueKeysWithValues: (0..<15).map { ("k\($0)", JSONValue.int(Int64($0))) })))
        #expect(many.fields.count == ProposalCard.maxFields && !many.full)
        #expect(ProposalCard.generic(title: "T", summary: nil, input: .string("just text")).fields == [.init(label: "input", value: "just text", kind: .code)])
        #expect(ProposalCard.generic(title: "T", summary: nil, input: nil).fields.isEmpty)
        // An input more than Peel keeps: left out, and the card says not everything is shown.
        let huge = try ProposalRecord(strut: Data("""
        {"id":"huge-record-1","step":"x/y","status":"pending","by":{"workflow":"w","runId":"r"},"title":"T",
         "input":{"blob":"\(String(repeating: "y", count: ProposalRecord.maxInputBytes))"}}
        """.utf8))
        #expect(huge.input == nil && huge.inputCut && huge.inputText == nil && !huge.shownCard.full && huge.shownCard.fields.isEmpty)
        // Another card version is a card Peel cannot read: the input stands in, never whole, and no key accepts it.
        let v2 = try ProposalRecord(strut: Data(#"{"id":"v2-record-11","step":"x/y","status":"pending","by":{"workflow":"w","runId":"r"},"title":"T","card":{"v":2,"title":"T","fields":[{"label":"Node","value":"n1","danger":true}]},"input":{"ref_id":"n1"}}"#.utf8))
        #expect(v2.card == nil && v2.cardUnreadable && !v2.shownCard.full && !v2.acceptsByKey)
        #expect(v2.shownCard.fields == [.init(label: "ref_id", value: "n1")])
        #expect(!record.cardUnreadable && record.acceptsByKey, "no card at all is an old record, read whole from its input")
        #expect(!(try ProposalRecord(strut: Self.json(#""status":"pending","#))).acceptsByKey, "a field warns")
    }

    /// Every word on a card was written by a model or another host: hidden
    /// and direction characters go, a field keeps its lines, a title is one
    /// line, and strut's caps hold whoever wrote the record.
    @Test func theRecordsWordsAreCleanedAndCapped() throws {
        let record = try ProposalRecord(strut: Data("""
        {"id":"clean-record-1","step":"x/y\\u202E","status":"pending","by":{"workflow":"w","runId":"r"},
         "title":"Add\\u200B Concept:\\nTea\\u202E","summary":"one\\r\\ntwo\\n\\n\\n\\nthree\\u0007","rationale":"\\u2066why\\u2069",
         "card":{"v":1,"title":"Add Concept: Tea","fields":[{"label":"a\\nb","value":"line\\tone\\nline two\\u200B","danger":"true"},
                 {"label":"long","value":"\(String(repeating: "z", count: 3000))"},
                 {"label":"code","value":"{\\n  \\"a\\": 1,  \\n    \\"b\\": 2\\n}\\n\\n\\n","kind":"code"}],"actions":{"accept":"<<<Go\\n","reject":""},"full":"false"}}
        """.utf8))
        #expect(record.step == "x/y" && record.title == "Add Concept: Tea" && record.summary == "one\ntwo\n\nthree" && record.rationale == "why")
        let card = try #require(record.card)
        #expect(card.fields[0].label == "a b" && card.fields[0].value == "line\tone\nline two" && card.fields[0].danger)
        #expect(card.fields[1].value.count == ProposalCard.maxValue && card.fields[1].value.hasSuffix("…"))
        // Indentation stays (code reads as code); trailing blanks and lines go.
        #expect(card.fields[2].value == "{\n  \"a\": 1,\n    \"b\": 2\n}")
        #expect(card.accept == "<< <Go" && card.reject == "Reject" && !card.full)
    }

    /// What is kept of a proposal survives a reopen as it was read, a later
    /// read replaces it (its first final read noted once), and a
    /// box's long final one is forgotten while Peel's own strut's stay.
    @Test func keptProposalsSurviveAReopenAndOldWorkspaceOnesGo() throws {
        let profile = TempProfile()
        let record = try ProposalRecord(strut: Self.json(#""status":"pending","#))
        let readAt = Date(timeIntervalSince1970: 1_800_000_000)
        let box = ProposalSource.box(URL(string: "https://acme.example.com")!)
        do {
            let storage = try profile.storage()
            try storage.keepProposal(KeptProposal(source: .local, record: record, request: "proposal:p3f9aKq2xy", notAfter: 1_800_086_400, readAt: readAt))
            var org = KeptProposal(source: box, record: record, readAt: readAt)
            org.record.id = "acme-record-01"
            try storage.keepProposal(org)
            var old = org
            old.record.id = "acme-record-02"
            old.record.status = .applied
            old.ending = .final(readAt.addingTimeInterval(-8 * 24 * 3600))
            try storage.keepProposal(old)
            var oldLocal = KeptProposal(source: .local, record: record, request: "proposal:older", readAt: readAt, answeredAt: readAt)
            oldLocal.record.id = "local-record-02"
            oldLocal.record.status = .rejected
            oldLocal.ending = old.ending
            try storage.keepProposal(oldLocal)
            var gone = org
            gone.record.id = "acme-record-03"
            gone.ending = .gone(readAt)
            try storage.keepProposal(gone)
        }
        let storage = try profile.storage()
        var kept = try storage.proposals()
        #expect(kept.count == 5)
        let local = try #require(kept.first { $0.record.id == "p3f9aKq2xy" })
        #expect(local.source == .local && local.request == "proposal:p3f9aKq2xy" && local.notAfter == 1_800_086_400 && local.readAt == readAt && !local.isOver)
        #expect(kept.first { $0.record.id == "local-record-02" }?.answeredAt == readAt)
        #expect(kept.first { $0.record.id == "acme-record-03" }?.ending == .gone(readAt), "how it ended comes back")
        #expect(local.record == record && local.key == ProposalKey(source: .local, id: "p3f9aKq2xy"))
        #expect(kept.first { $0.record.id == "acme-record-01" }?.source == box)
        // Expired while open on this Mac: past the card's time, and never a box's.
        #expect(local.isExpired(at: Date(timeIntervalSince1970: 1_800_086_401)) && !local.isExpired(at: Date(timeIntervalSince1970: 1_800_086_400)))
        #expect(!kept.first { $0.record.id == "acme-record-01" }!.isExpired(at: .distantFuture))
        // A later read: the record in its place, final noted once.
        var applied = record
        applied.status = .applied
        let later = local.updated(with: applied, at: readAt.addingTimeInterval(60))
        #expect(later.ending == .final(readAt.addingTimeInterval(60)) && later.readAt == readAt.addingTimeInterval(60))
        #expect(later.updated(with: applied, at: readAt.addingTimeInterval(120)).ending == .final(readAt.addingTimeInterval(60)))
        // strut says it is open after all: open again here.
        #expect(later.updated(with: record, at: readAt.addingTimeInterval(180)).ending == nil)
        try storage.keepProposal(later)
        kept = try storage.proposals()
        #expect(kept.count == 5 && kept.first { $0.record.id == "p3f9aKq2xy" }?.record.status == .applied)
        try storage.forgetOrgProposals(endedBefore: readAt.addingTimeInterval(-7 * 24 * 3600))
        #expect(Set(try storage.proposals().map(\.record.id)) == ["p3f9aKq2xy", "acme-record-01", "acme-record-03", "local-record-02"])
    }

    /// A box's strut asked with the person's token: only their own
    /// pending proposals (another person's never shown, though a strut from
    /// before #404 lists them), one record by id (gone, or not theirs), and a
    /// decision as strut answers it.
    @Test func aWorkspacesProposalsAreReadAndDecidedWithThePersonsToken() async throws {
        let mine = String(decoding: Self.json(#""status":"pending","#), as: UTF8.self)
        let theirs = mine.replacingOccurrences(of: #""actor":"tom""#, with: #""actor":"kate""#).replacingOccurrences(of: "p3f9aKq2xy", with: "kates-record")
        let applied = String(decoding: Self.json(#""status":"applied","decision":{"action":"accept","by":"tom","at":"2026-10-31T10:05:00Z"},"result":{"at":"2026-10-31T10:05:03Z"},"#), as: UTF8.self)
        let strut = try await HTTPStub { _, request in
            guard request.contains("Authorization: Bearer person-token") else { return (401, #"{"error":"unauthorized"}"#) }
            let line = request.prefix { $0 != "\r" }
            switch true {
            case line.hasPrefix("GET /lab/proposals?status=pending "):
                return (200, #"{"proposals":[\#(mine),\#(theirs),{"id":"odd","status":"strange"}]}"#)
            case line.hasPrefix("GET /lab/proposals/p3f9aKq2xy "): return (200, mine)
            case line.hasPrefix("GET /lab/proposals/another-one "): return (200, mine)
            case line.hasPrefix("GET /lab/proposals/kates-record "): return (404, #"{"error":"No proposal"}"#)
            case line.hasPrefix("GET /lab/proposals/secret-one "): return (403, #"{"error":"forbidden"}"#)
            case line.hasPrefix("GET /lab/proposals/broken-one "): return (500, #"{"error":"boom"}"#)
            case line.hasPrefix("POST /lab/proposals/p3f9aKq2xy/decide "):
                return request.contains(#"{"action":"accept"}"#) ? (200, applied) : (400, #"{"error":"action must be 'accept' or 'reject'"}"#)
            case line.hasPrefix("POST /lab/proposals/kates-record/decide "): return (403, #"{"error":"forbidden: proposal \"kates-record\" is not yours to decide"}"#)
            case line.hasPrefix("POST /lab/proposals/done-before/decide "):
                return (409, #"{"error":"Proposal is applied","proposal":\#(applied.replacingOccurrences(of: "p3f9aKq2xy", with: "done-before"))}"#)
            case line.hasPrefix("POST /lab/proposals/odd-answer/decide "): return (409, #"{"error":"decided","proposal":\#(applied)}"#)
            case line.hasPrefix("POST /lab/proposals/vanished/decide "): return (404, "{}")
            case line.hasPrefix("POST /lab/proposals/admin-one/decide "):
                return (403, #"{"error":"admin_required: only an admin of this strut server accepts \"Grant\" (app/grant) — ask one to accept it. You may still reject it."}"#)
            case line.hasPrefix("POST /lab/proposals/sig-needed/decide "):
                return (403, #"{"error":"admin_signature_required: accepting this admin proposal with a person token requires a fresh Sphinx key signature"}"#)
            default: return (500, "{}")
            }
        }
        defer { strut.stop() }
        let client = try StrutProposalClient(strut: try #require(URL(string: "http://127.0.0.1:\(strut.port)/lab")), token: "person-token", name: "Acme")
        let (listed, others, viewerAdmin) = try await client.pending(actor: "tom")
        #expect(listed.map(\.id) == ["p3f9aKq2xy"] && others == 1 && !viewerAdmin, "older strut omitting viewer fails closed")
        let readOne = try await client.proposal("p3f9aKq2xy")
        #expect(readOne.read == .record(listed[0]) && readOne.viewerAdmin == false)
        let readGone = try await client.proposal("kates-record")
        #expect(readGone.read == .gone && readGone.viewerAdmin == nil)
        let readForbidden = try await client.proposal("secret-one")
        #expect(readForbidden.read == .forbidden && readForbidden.viewerAdmin == nil)
        await #expect(throws: PeelError.self) { try await client.proposal("../etc") }
        // A strut answering for another proposal is not read; one failing refuses by status.
        await #expect(throws: PeelError.self) { try await client.proposal("another-one") }
        await #expect(throws: StrutRefusal(status: 500, name: "Acme")) { try await client.proposal("broken-one") }
        guard case .decided(let after) = try await client.decide("p3f9aKq2xy", accept: true) else {
            Issue.record("not decided")
            return
        }
        #expect(after.status == .applied && after.decision?.by == "tom")
        #expect(try await client.decide("kates-record", accept: false) == .notYours("forbidden: proposal \"kates-record\" is not yours to decide"))
        var doneBefore = after
        doneBefore.id = "done-before"
        #expect(try await client.decide("done-before", accept: true) == .alreadyDecided(doneBefore, "Proposal is applied"))
        // A 409 whose record is another proposal's: the words alone.
        #expect(try await client.decide("odd-answer", accept: true) == .alreadyDecided(nil, "decided"))
        #expect(try await client.decide("vanished", accept: true) == .gone)
        #expect(try await client.decide("admin-one", accept: true) == .adminOnly, "only an admin accepts it: its own answer, not \"not yours\"")
        #expect(try await client.decide("sig-needed", accept: true) == .adminSignatureRequired, "missing admin signature is distinct from notYours and adminOnly")
        // Decided with the token, the action alone, never an edit to the input.
        let decide = try #require(strut.requests.first { $0.hasPrefix("POST /lab/proposals/p3f9aKq2xy/decide") })
        #expect(decide.hasSuffix(#"{"action":"accept"}"#) && decide.contains("Authorization: Bearer person-token"))
        // A server whose address Peel would not send a token to; one that no longer takes the token.
        #expect(throws: PeelError.self) { try StrutProposalClient(strut: try #require(URL(string: "http://acme.example/lab")), token: "person-token", name: "Acme") }
        let stale = try StrutProposalClient(strut: try #require(URL(string: "http://127.0.0.1:\(strut.port)/lab")), token: "old-token", name: "Acme")
        await #expect(throws: StrutRefusal(status: 401, name: "Acme")) { try await stale.pending(actor: "tom") }
        #expect(StrutRefusal(status: 401, name: "Acme").isAuth && !StrutRefusal(status: 500, name: "Acme").isAuth)
        // A box's member token no longer taken is a 401 for each of the three calls, which `Boxes` renews once.
        let link = BoxLink(url: try #require(URL(string: "http://127.0.0.1:\(strut.port)/lab")), actor: "tom", name: nil, token: "old-token",
                           exp: .distantFuture, linkedAt: .now, renewedAt: .now)
        let box = try BoxClient(box: link.url).proposals(link)
        let refused = StrutRefusal(status: 401, name: "127.0.0.1")
        await #expect(throws: refused) { try await box.pending(actor: "tom") }
        await #expect(throws: refused) { try await box.proposal("p3f9aKq2xy") }
        await #expect(throws: refused) { try await box.decide("p3f9aKq2xy", accept: false) }
        #expect(!"\(box)".contains("old-token") && !String(reflecting: box).contains("old-token"), "never described with its token")
    }

    /// `viewer.admin` is read from `GET /proposals` and `GET /proposals/:id`
    /// (strictly JSON `true`, failing closed on `false`, missing, or non-bool),
    /// own-only filtering stays enforced, and `decide` sends the optional
    /// `signature: { challenge, key, sig }` object.
    @Test func viewerAdminAndSignedAdminAcceptAreReadAndPosted() async throws {
        let mine = String(decoding: Self.json(#""status":"pending","approver":"admin","#), as: UTF8.self)
        let theirs = mine.replacingOccurrences(of: #""actor":"tom""#, with: #""actor":"kate""#).replacingOccurrences(of: "p3f9aKq2xy", with: "kates-record")
        let applied = String(decoding: Self.json(#""status":"applied","approver":"admin","decision":{"action":"accept","by":"tom","at":"2026-10-31T10:05:00Z"},"#), as: UTF8.self)
        let oneAdmin = String(decoding: Self.json(#""status":"pending","approver":"admin","viewer":{"admin":true},"#), as: UTF8.self)
        let oneNonAdmin = String(decoding: Self.json(#""status":"pending","approver":"admin","viewer":{"admin":false},"#), as: UTF8.self)
        let oneBadViewer = String(decoding: Self.json(#""status":"pending","approver":"admin","viewer":{"admin":"true"},"#), as: UTF8.self)
        let strut = try await HTTPStub { _, request in
            let line = request.prefix { $0 != "\r" }
            switch true {
            case line.hasPrefix("GET /admin/proposals?status=pending "):
                return (200, #"{"proposals":[\#(mine),\#(theirs)],"viewer":{"admin":true}}"#)
            case line.hasPrefix("GET /member/proposals?status=pending "):
                return (200, #"{"proposals":[\#(mine)],"viewer":{"admin":false}}"#)
            case line.hasPrefix("GET /bad/proposals?status=pending "):
                return (200, #"{"proposals":[\#(mine)],"viewer":{"admin":"true"}}"#)
            case line.hasPrefix("GET /admin/proposals/p3f9aKq2xy "): return (200, oneAdmin)
            case line.hasPrefix("GET /member/proposals/p3f9aKq2xy "): return (200, oneNonAdmin)
            case line.hasPrefix("GET /bad/proposals/p3f9aKq2xy "): return (200, oneBadViewer)
            case line.hasPrefix("POST /admin/proposals/p3f9aKq2xy/decide "): return (200, applied)
            default: return (404, "{}")
            }
        }
        defer { strut.stop() }
        let adminClient = try StrutProposalClient(strut: try #require(URL(string: "http://127.0.0.1:\(strut.port)/admin")), token: "tok", name: "Acme")
        let memberClient = try StrutProposalClient(strut: try #require(URL(string: "http://127.0.0.1:\(strut.port)/member")), token: "tok", name: "Acme")
        let badClient = try StrutProposalClient(strut: try #require(URL(string: "http://127.0.0.1:\(strut.port)/bad")), token: "tok", name: "Acme")

        let adminList = try await adminClient.pending(actor: "tom")
        #expect(adminList.viewerAdmin && adminList.mine.map(\.id) == ["p3f9aKq2xy"] && adminList.others == 1, "own-only filter stays enforced for admins")
        #expect(try await memberClient.pending(actor: "tom").viewerAdmin == false)
        #expect(try await badClient.pending(actor: "tom").viewerAdmin == false, "non-bool viewer.admin fails closed")

        #expect(try await adminClient.proposal("p3f9aKq2xy").viewerAdmin == true)
        #expect(try await memberClient.proposal("p3f9aKq2xy").viewerAdmin == false)
        #expect(try await badClient.proposal("p3f9aKq2xy").viewerAdmin == false)

        let challenge = try #require(BoxChallenge(BoxFixture.challenge(host: "127.0.0.1", actor: nil, name: nil, proposal: "p3f9aKq2xy")))
        let sig = ProposalSignature(challenge: challenge, signed: VisitorSignature(key: "02ab", sig: "1f2e", address: "02ab_03cd_7"))
        guard case .decided(let after) = try await adminClient.decide("p3f9aKq2xy", accept: true, signature: sig) else {
            Issue.record("not decided")
            return
        }
        #expect(after.status == .applied)
        let req = try #require(strut.requests.first { $0.hasPrefix("POST /admin/proposals/p3f9aKq2xy/decide ") })
        let rawBody = try #require(req.components(separatedBy: "\r\n\r\n").last)
        let body = try #require(JSONValue(data: Data(rawBody.utf8)))
        #expect(body["action"]?.string == "accept")
        #expect(body["signature"]?["challenge"]?.string == challenge.text)
        #expect(body["signature"]?["key"]?.string == "02ab")
        #expect(body["signature"]?["sig"]?.string == "1f2e")
        #expect(body["signature"]?["address"] == nil, "only challenge, key and sig go in signature")
    }
}

// MARK: - In a tribe

extension ProposalTests {
    static let acmeBoxURL = URL(string: "https://acme.example.com")!
    static let acmeBox = ProposalSource.box(acmeBoxURL)

    /// Jamie's post in a tribe from a linked box, with the proposals it made (`metadata.strut`).
    static func post(box: String = "https://acme.example.com", conversation: String = "host/sphinx/3f9a0c21b7e4",
                     proposals: String, type: Int = MessageType.text, deleted: Bool = false,
                     uuid: String = "post-1", replyTo: String? = nil, alias: String = "Jamie", at timestamp: Int64 = 1_800_000_000_000) throws -> Message {
        let metadata = #"{"strut":{"box":"\#(box)","conversation":"\#(conversation)","artifacts":[],"proposals":\#(proposals)}}"#
        var message = Message.fixture(uuid: uuid, type: type, chat: "02tribe", fromMe: false, sender: sender(alias: alias),
                                      body: try Engine.json(["content": "Waiting for Tom to approve", "metadata": metadata]),
                                      content: "Waiting for Tom to approve", timestamp: timestamp, replyUUID: replyTo, threadUUID: replyTo)
        message.deleted = deleted
        return message
    }

    static let proposedEntries = #"""
        [{"id":"p-install-1","step":"package/install","title":"Install the package acme/linear",
          "status":"pending","url":"/proposals/p-install-1","createdAt":"2026-10-31T10:00:00Z","extra":1},
         {"id":"p-node-2","step":"graph/create-node","title":"Create a node","status":"pending","url":"/proposals/p-node-2"},
         {"id":"bad status","step":"x","status":"weird","url":"/proposals/x"},
         {"id":"no-step","status":"pending","url":"/proposals/no-step"},
         {"id":"p-install-1","step":"package/install","title":"Twice","status":"pending","url":"/proposals/p-install-1"},
         "not an object"]
        """#

    static let outcomeEntries = #"""
        [{"id":"p-install-1","status":"failed","title":"Install the package acme/linear","step":"package/install","error":"npm said no‮"}]
        """#

    /// A post that made proposals gives each as a stub; a reply says how one
    /// ended; what Peel cannot read is skipped; a box that is not https, a
    /// post that is not text, a deleted one, or one naming no proposal gives nothing.
    @Test func aTribePostsProposalsAndTheirOutcomesAreRead() throws {
        let post = try #require(Self.post(proposals: Self.proposedEntries).strutProposals)
        #expect(post.source == Self.acmeBox && post.outcomes.isEmpty)
        #expect(post.proposed.map(\.id) == ["p-install-1", "p-node-2"], "a status not known, no step, not an object, an id twice: skipped")
        let install = post.proposed[0]
        #expect(install.step == "package/install" && install.status == .pending && install.isStub)
        #expect(install.createdAt == Date(iso8601: "2026-10-31T10:00:00Z") && install.input == nil)
        #expect(post.proposed[1].card == nil && post.proposed[1].shownCard.title == "Create a node" && post.proposed[1].shownCard.fields.isEmpty)
        #expect(post.proposed[1].acceptsByKey)

        let reply = try #require(Self.post(proposals: Self.outcomeEntries, uuid: "reply-1", replyTo: "post-1").strutProposals)
        #expect(reply.proposed.isEmpty && reply.outcomes.count == 1)
        #expect(reply.outcomes[0].id == "p-install-1" && reply.outcomes[0].status == .failed && reply.outcomes[0].result?.error == "npm said no", "the error cleaned")

        #expect(try Self.post(box: "http://not-https.example", proposals: Self.proposedEntries).strutProposals == nil)
        #expect(try Self.post(proposals: Self.proposedEntries, type: MessageType.attachment).strutProposals == nil)
        #expect(try Self.post(proposals: Self.proposedEntries, deleted: true).strutProposals == nil)
        #expect(try Self.post(proposals: "[]").strutProposals == nil)
        #expect(try Self.post(proposals: #"[{"id":"p-install-1","step":"package/install","status":"pending"}]"#).strutProposals == nil,
                "an outcome saying pending says nothing")
        #expect(try Self.post(proposals: #"["not an object"]"#).strutProposals == nil)
        let artifactsOnly = Message.fixture(uuid: "d1", chat: "02tribe", sender: sender(alias: "Jamie"),
                                            body: try Engine.json(["content": "a plan", "metadata": #"{"strut":{"box":"https://acme.example.com","artifacts":[{"title":"Plan","url":"https://acme.example/plan"}]}}"#]))
        #expect(artifactsOnly.strutProposals == nil && artifactsOnly.strutArtifacts.count == 1)
    }

    /// What the tribe's posts say of a kept proposal, in whichever order
    /// they come: the post that made it gives the stub and where it is,
    /// its reply how it ended, and the later word wins, so a copy of the
    /// post coming round again never reopens a decided one, nor does a
    /// reply; a record read from strut first keeps its input and takes the
    /// posts' clock; an answer by a reply that Jamie has not ended in time
    /// is stale, and only then.
    @Test func aTribesPostsMoveAKeptProposalInAnyOrder() throws {
        let made = try #require(Self.post(proposals: Self.proposedEntries).strutProposals).proposed[0]
        let ended = try #require(Self.post(proposals: Self.outcomeEntries, uuid: "reply-1", replyTo: "post-1").strutProposals).outcomes[0]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let t1 = t0.addingTimeInterval(60)
        let post = TribePost(tribe: "02tribe", uuid: "post-1", poster: "Jamie", conversation: "host/sphinx/3f9a0c21b7e4")
        // Made, then ended.
        var kept = KeptProposal(source: Self.acmeBox, record: made, readAt: t0, post: post)
        #expect(!kept.isOver && kept.post == post && !kept.fromStrut)
        kept.take(outcome: ended, at: t1)
        #expect(kept.record.status == .failed && kept.record.result?.error == "npm said no" && kept.ending == .final(t1) && kept.readAt == t1)
        kept.take(carrier: made, on: post, at: t0)
        #expect(kept.record.status == .failed && kept.ending == .final(t1) && kept.readAt == t1, "the post coming round again changes nothing")
        // Ended, then made.
        var late = KeptProposal(source: Self.acmeBox, record: ended, readAt: t1, post: post)
        #expect(late.isOver && late.record.card == nil)
        late.take(carrier: made, on: post, at: t0)
        #expect(late.record.status == .failed && late.record.result?.error == "npm said no" && late.ending == .final(t1) && late.post == post)
        // A reply never reopens a decided one, nor says "pending" of it; an older reply says nothing.
        var open = ended
        open.status = .pending
        late.take(outcome: open, at: t1.addingTimeInterval(60))
        var applied = ended
        applied.status = .applied
        late.take(outcome: applied, at: t0)
        #expect(late.record.status == .failed && late.ending == .final(t1))
        // strut's record read first (the person's own list, dated by this Mac's clock) keeps its input
        // when the post has none, and takes the posts' clock from the post on.
        var listed = KeptProposal(source: Self.acmeBox, record: made, readAt: t1.addingTimeInterval(3600))
        listed.record.input = .object(["package": .string("acme/linear")])
        #expect(listed.fromStrut)
        listed.take(carrier: made, on: post, at: t0)
        #expect(listed.record.input != nil && listed.post == post && listed.readAt == t0 && !listed.fromStrut)
        listed.take(outcome: ended, at: t1)
        #expect(listed.record.status == .failed, "a reply dated before the list's read still counts")
        // An answer by a reply, waiting on Jamie.
        var answered = KeptProposal(source: Self.acmeBox, record: made, readAt: t0, answeredAt: t1, post: post, answer: true)
        #expect(answered.answerStaleAt == t1.addingTimeInterval(KeptProposal.answerPatience))
        #expect(!answered.isAnswerStale(at: t1.addingTimeInterval(KeptProposal.answerPatience - 1)))
        #expect(answered.isAnswerStale(at: t1.addingTimeInterval(KeptProposal.answerPatience)))
        answered.record.status = .accepted
        #expect(answered.answerStaleAt == nil, "the step runs: Jamie has it")
        answered.record.status = .pending
        answered.ending = .final(t1)
        #expect(answered.answerStaleAt == nil)
        var notInATribe = answered
        notInATribe.ending = nil
        notInATribe.post = nil
        #expect(notInATribe.answerStaleAt == nil)
    }

    /// A post that sends a stub (strut's plans/proposal-links.md): its card
    /// is strut's, read with the person's token in the stub's place, and
    /// kept when the stub comes round again; the read takes strut's word on
    /// how it stands but never reopens one the posts ended, and leaves the
    /// card on its post and the posts' clock.
    @Test func aStubsCardIsStrutsRecordReadInItsPlace() throws {
        let entries = try #require(Self.post(proposals: Self.proposedEntries).strutProposals).proposed
        let stub = entries[1]
        #expect(stub.isStub && !stub.isStrutsRecord)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let t1 = t0.addingTimeInterval(60)
        let post = TribePost(tribe: "02tribe", uuid: "post-1", poster: "Jamie", conversation: "host/sphinx/3f9a0c21b7e4")
        var kept = KeptProposal(source: Self.acmeBox, record: stub, readAt: t0, post: post)
        #expect(kept.cardFromStrut && !KeptProposal(source: Self.acmeBox, record: stub, readAt: t0).cardFromStrut)
        let read = try ProposalRecord(strut: Data(#"""
            {"id":"p-node-2","step":"graph/create-node","title":"Create a node","status":"pending","rationale":"You asked.",
             "by":{"workflow":"orchestrator","runId":"r1","actor":"tom"},"input":{"name":"Tea"},
             "card":{"v":1,"title":"Create a node","fields":[{"label":"Name","value":"Tea"}],"full":true}}
            """#.utf8))
        kept.take(read: read)
        #expect(kept.record.card?.fields.map(\.label) == ["Name"] && kept.record.input == .object(["name": .string("Tea")]))
        #expect(kept.record.rationale == "You asked." && kept.record.by.actor == "tom" && kept.cardFromStrut && !kept.record.isStub)
        #expect(kept.post == post && kept.readAt == t0 && !kept.isOver)
        kept.take(carrier: stub, on: post, at: t0)
        #expect(kept.record.card?.fields.map(\.label) == ["Name"] && kept.record.rationale == "You asked." && kept.record.by.actor == "tom",
                "the stub coming round again keeps strut's card")
        // Jamie's word that the step runs, then that it is done; a read that left before either
        // still says pending: it never takes the card back.
        var running = stub
        running.status = .accepted
        kept.take(outcome: running, at: t0.addingTimeInterval(30))
        kept.take(read: read)
        #expect(kept.record.status == .accepted && !kept.isOver)
        var applied = stub
        applied.status = .applied
        kept.take(outcome: applied, at: t1)
        kept.take(read: read)
        #expect(kept.record.status == .applied && kept.ending == .final(t1) && kept.readAt == t1)
        // strut's word otherwise wins: decided elsewhere, the read ends it.
        var open = KeptProposal(source: Self.acmeBox, record: stub, readAt: t0, post: post)
        var rejected = read
        rejected.status = .rejected
        open.take(read: rejected)
        #expect(open.record.status == .rejected && open.ending == .final(t0) && open.readAt == t0)
        // Who proposed it is never a post's to say: a post's `by` is not read, so its card is never taken for strut's.
        let claimed = try #require(Self.post(proposals: """
            [{"id":"p-claim-1","step":"x/y","title":"T","status":"pending","url":"/proposals/p-claim-1","by":{"workflow":"w","runId":"r9","actor":"kate"},
              "card":{"v":1,"title":"T","fields":[{"label":"a","value":"b"}],"full":true}}]
            """).strutProposals).proposed[0]
        #expect(claimed.by == .init(workflow: "", runId: "", actor: nil) && !claimed.isStrutsRecord)
        #expect(KeptProposal(source: Self.acmeBox, record: claimed, readAt: t0, post: post).cardFromStrut)
    }

    /// A tribe's proposal comes back from the store with its post and the
    /// person's answer, and is never forgotten with a box's old ones.
    @Test func aTribesProposalIsKeptWithItsPostAndAnswer() throws {
        let profile = TempProfile()
        let made = try #require(Self.post(proposals: Self.proposedEntries).strutProposals).proposed[0]
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let post = TribePost(tribe: "02tribe", uuid: "post-1", poster: "Jamie", conversation: "host/sphinx/3f9a0c21b7e4")
        do {
            let storage = try profile.storage()
            try storage.keepProposal(KeptProposal(source: Self.acmeBox, record: made, readAt: t0, answeredAt: t0.addingTimeInterval(5), post: post, answer: false))
            var over = KeptProposal(source: Self.acmeBox, record: made, readAt: t0, ending: .final(t0.addingTimeInterval(-30 * 24 * 3600)), post: post)
            over.record.id = "p-old-tribe"
            over.record.status = .applied
            try storage.keepProposal(over)
            var orgs = KeptProposal(source: Self.acmeBox, record: made, readAt: t0, ending: .final(t0.addingTimeInterval(-30 * 24 * 3600)))
            orgs.record.id = "p-old-org"
            orgs.record.status = .applied
            try storage.keepProposal(orgs)
        }
        let storage = try profile.storage()
        let kept = try #require(try storage.proposals().first { $0.record.id == "p-install-1" })
        #expect(kept.post == post && kept.answer == false && kept.answeredAt == t0.addingTimeInterval(5))
        try storage.forgetOrgProposals(endedBefore: t0)
        #expect(Set(try storage.proposals().map(\.record.id)) == ["p-install-1", "p-old-tribe"], "a tribe's stays with its post")
    }

    /// The tribes' posts that may name a proposal, read from where the last
    /// look got to: someone else's text in a tribe whose body says
    /// `proposals`, never a direct message's or your own; the mark moves to
    /// the highest message stored, so the next look reads nothing twice.
    @Test func theTribesPostsNamingProposalsAreReadFromTheLastLook() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        let post = try Self.post(proposals: Self.proposedEntries, uuid: uuid(1))
        var mine = try Self.post(proposals: Self.proposedEntries, uuid: uuid(2))
        mine.fromMe = true
        var inDM = try Self.post(proposals: Self.proposedEntries, uuid: uuid(3))
        inDM.chat = "02dm"
        let plain = Message.fixture(uuid: uuid(4), chat: "02tribe", sender: sender(alias: "Kate"), content: "no proposals here", timestamp: 1_800_000_001_000)
        _ = try storage.apply(Storage.Commit(
            contacts: [(pubkey: "02tribe", ready: true), (pubkey: "02dm", ready: true)],
            messages: [(post, false, nil), (mine, false, nil), (inDM, false, nil), (plain, false, nil)],
            tribes: [Tribe(pubkey: "02tribe", name: "jamie", isOwner: true)]
        ))
        #expect(try storage.proposalPostsScanned() == 0)
        let first = try storage.proposalPosts(after: 0)
        #expect(first.posts.map(\.uuid) == [uuid(1)], "\(first.posts.map(\.uuid))")
        #expect(first.upTo >= 4)
        try storage.setProposalPostsScanned(first.upTo)
        #expect(try storage.proposalPostsScanned() == first.upTo)
        #expect(try storage.proposalPosts(after: first.upTo).posts.isEmpty)
        let later = try Self.post(proposals: Self.outcomeEntries, uuid: uuid(5), replyTo: uuid(1), at: 1_800_000_002_000)
        _ = try storage.apply(Storage.Commit(messages: [(later, false, nil)]))
        let next = try storage.proposalPosts(after: first.upTo)
        #expect(next.posts.map(\.uuid) == [uuid(5)] && next.upTo > first.upTo)
    }

    /// A value strut cut ends in "…" as shown, not in its marker, which is no
    /// link; a value whole, or one ending in other words, is shown as it is.
    @Test func aCutValueIsShownEndingInAnEllipsis() {
        let cut = ProposalCard.Field(label: "docs", value: "Insomnia is common" + ProposalCard.cutMarker)
        #expect(cut.shownValue == "Insomnia is common…")
        #expect(ProposalCard.Field(label: "name", value: "Insomnia").shownValue == "Insomnia")
        #expect(ProposalCard.Field(label: "note", value: "see full input").shownValue == "see full input")
    }

    /// A mark the first watch left (no version: it took none of the posts
    /// it read) counts as no look, so every post is read again; one this
    /// version made holds.
    @Test func aMarkTheFirstWatchLeftIsReadAgainFromTheStart() throws {
        let profile = TempProfile()
        let storage = try profile.storage()
        try storage.set("42", for: .proposalPostsScan)
        #expect(try storage.proposalPostsScanned() == 0)
        try storage.setProposalPostsScanned(42)
        #expect(try storage.proposalPostsScanned() == 42)
        // A mark from before a box's posts were read (version 3) is read again from the start too.
        try storage.set("3", for: .proposalPostsScanVersion)
        #expect(try storage.proposalPostsScanned() == 0)
    }
}

// MARK: - From a box

extension ProposalTests {
    /// The stub as a box's Jamie posts it (docs/box-proposals.md, §4),
    /// with a `by` and an `approver` of the post's own, which are never read.
    static let boxStub = #"""
        [{"id":"p-grant-1","step":"app/grant","title":"Let Board read your calendar","status":"pending",
          "url":"/proposals/p-grant-1","by":{"actor":"mallory"},"approver":"admin"}]
        """#

    /// A box's Jamie's post with `strut` as its `metadata.strut`.
    static func boxPost(_ strut: String) throws -> Message {
        Message.fixture(uuid: "post-1", chat: "02tribe", fromMe: false, sender: sender(alias: "Jamie"),
                        body: try Engine.json(["content": "Waiting for Ada to approve in Peel or the Jamie app",
                                               "metadata": #"{"strut":\#(strut)}"#]),
                        content: "Waiting for Ada to approve in Peel or the Jamie app")
    }

    /// A box's post names its box, read as a link is kept (`Seller.base`),
    /// and the host conversation its turn ran in. A box Peel would send no
    /// token to, a conversation that is not a host's (the person's own Jamie
    /// app chat) or none, today's daemon's post (no box) and a post naming a
    /// workspace beside its box read as none.
    @Test func aBoxsPostIsReadByItsAddressAndConversation() throws {
        let read = try #require(try Self.boxPost(
            #"{"box":"HTTPS://Strut.Peel.Stakwork.AI:443/","conversation":"host/sphinx/3f9a0c21b7e4","proposals":\#(Self.boxStub)}"#
        ).strutProposals)
        let box = try #require(Seller.base("https://strut.peel.stakwork.ai"))
        #expect(read.source == .box(box) && read.conversation == "host/sphinx/3f9a0c21b7e4")
        #expect(read.proposed.map(\.id) == ["p-grant-1"] && read.proposed[0].isStub)
        #expect(read.proposed[0].by.actor == nil && read.proposed[0].approver == nil, "who proposed it, and who accepts it, are strut's to say")
        // A card, input, summary or reason sent with it is the post's own words: a box's is read as its stub alone.
        let forged = try #require(try Self.boxPost(
            #"{"box":"https://strut.peel.stakwork.ai","conversation":"host/sphinx/3f9a0c21b7e4","proposals":\#(Self.proposedEntries)}"#
        ).strutProposals).proposed
        #expect(forged.map(\.id) == ["p-install-1", "p-node-2"] && forged.allSatisfy(\.isStub))
        #expect(forged[0].card == nil && forged[0].summary == nil && forged[0].rationale == nil)
        // Kept as `box:<address>`, which reads back as that box and is never a peer id.
        #expect(read.source.rawValue == "box:https://strut.peel.stakwork.ai" && ProposalSource(rawValue: read.source.rawValue) == read.source)
        #expect(ProposalSource(rawValue: "box:not an address") == nil)
        // A workspace's peer id, as an earlier build stored a Hive workspace's proposal: no source, so its row reads as none.
        #expect(ProposalSource(rawValue: "acme") == nil && ProposalSource(rawValue: "") == .local)

        for strut in [
            #"{"box":"http://strut.evil.example","conversation":"host/sphinx/3f9a0c21b7e4","proposals":\#(Self.boxStub)}"#,
            #"{"box":"https://ada@strut.peel.stakwork.ai","conversation":"host/sphinx/3f9a0c21b7e4","proposals":\#(Self.boxStub)}"#,
            #"{"box":"https://strut.peel.stakwork.ai","conversation":"ada-3f9a/chat-7","proposals":\#(Self.boxStub)}"#,
            #"{"box":"https://strut.peel.stakwork.ai","conversation":"host/sphinx/../x","proposals":\#(Self.boxStub)}"#,
            #"{"box":"https://strut.peel.stakwork.ai","proposals":\#(Self.boxStub)}"#,
            #"{"conversation":"host/sphinx/3f9a0c21b7e4","proposals":[{"id":"p-grant-1","title":"Let Board read your calendar"}]}"#,
            #"{"workspace":"acme","box":"https://strut.peel.stakwork.ai","conversation":"host/sphinx/3f9a0c21b7e4","proposals":\#(Self.boxStub)}"#,
        ] {
            #expect(try Self.boxPost(strut).strutProposals == nil, "\(strut)")
        }
    }

    /// strut's record says who may accept it (`approver: "admin"`) and the
    /// thread it was made in (`by.conversation`), each read only in strut's
    /// own form. A box's post's card is a record made in the conversation
    /// the post names, and its buttons are only for the person that record
    /// names; kept, the post's conversation comes back with it.
    @Test func aBoxsCardIsOnlyTheRecordItsConversationMade() throws {
        func record(conversation: String, extra: String = "") throws -> ProposalRecord {
            try ProposalRecord(strut: Data(#"""
                {"id":"p-grant-1","step":"app/grant","title":"Let Board read your calendar","status":"pending",\#(extra)
                 "by":{"workflow":"orchestrator","runId":"r1","actor":"ada-3f9a","conversation":"\#(conversation)"}}
                """#.utf8))
        }
        let made = try record(conversation: "host/sphinx/3f9a0c21b7e4", extra: #""approver":"admin","#)
        #expect(made.onlyAdminAccepts && made.by.conversation == "host/sphinx/3f9a0c21b7e4")
        let odd = try record(conversation: "host/sphinx/3f9a0c21b7e4 ", extra: #""approver":"owner","#)
        #expect(!odd.onlyAdminAccepts && odd.approver == "owner" && odd.by.conversation == nil, "only \"admin\" is an admin's; a thread not in strut's form is not read")
        let own = try record(conversation: "ada-3f9a/chat-7")

        let box = ProposalSource.box(try #require(URL(string: "https://strut.peel.stakwork.ai")))
        let post = TribePost(tribe: "02tribe", uuid: "post-1", poster: "Jamie", conversation: "host/sphinx/3f9a0c21b7e4")
        #expect(post.carries(made, from: box))
        #expect(!post.carries(own, from: box) && !post.carries(odd, from: box), "the person's own thread, or none read: not this post's")
        #expect(!TribePost(tribe: "02tribe", uuid: "post-1").carries(made, from: box), "a box's post naming no conversation carries none")

        // Whose buttons: the person the record names, by their link's actor there; no owner's.
        var kept = KeptProposal(source: box, record: made, readAt: .now, post: post)
        #expect(kept.boxDecider(actor: "ada-3f9a") == .you && kept.boxDecider(actor: "kate-77") == .notHere && kept.boxDecider(actor: nil) == .notHere)
        #expect(!TribeDecider.notHere.answers)
        kept.record = try #require(try Self.boxPost(#"{"box":"https://strut.peel.stakwork.ai","conversation":"host/sphinx/3f9a0c21b7e4","proposals":\#(Self.boxStub)}"#)
            .strutProposals).proposed[0]
        #expect(kept.boxDecider(actor: "ada-3f9a") == .notHere, "the post's stub names no one")

        let profile = TempProfile()
        try profile.storage().keepProposal(KeptProposal(source: box, record: made, readAt: .now, post: post))
        let back = try #require(try profile.storage().proposals().first)
        #expect(back.source == box && back.post?.conversation == "host/sphinx/3f9a0c21b7e4" && back.record.onlyAdminAccepts)
        #expect(back.record.by.conversation == "host/sphinx/3f9a0c21b7e4")
    }

    /// Dismissing a finished proposal persists `dismissedAt`; updating it with a final record
    /// keeps it dismissed, while reopening it clears `dismissedAt` along with `ending`.
    @Test func aDismissedProposalRoundTripsAndReopensCleanly() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let t1 = t0.addingTimeInterval(30)
        let rejected = try ProposalRecord(strut: Data(#"""
            {"id":"p-dismiss-1","step":"app/grant","title":"Grant access","status":"rejected",
             "by":{"workflow":"orchestrator","runId":"r1","actor":"ada-3f9a"}}
            """#.utf8))
        let kept = KeptProposal(source: Self.acmeBox, record: rejected, readAt: t0, ending: .final(t0), dismissedAt: t1)
        #expect(kept.isOver && kept.isDismissed)

        let profile = TempProfile()
        try profile.storage().keepProposal(kept)
        let back = try #require(try profile.storage().proposals().first)
        #expect(back.dismissedAt == t1 && back.isDismissed)

        let stillRejected = back.updated(with: rejected, at: t1.addingTimeInterval(10))
        #expect(stillRejected.dismissedAt == t1 && stillRejected.isDismissed)

        var reopened = rejected
        reopened.status = .pending
        let open = back.updated(with: reopened, at: t1.addingTimeInterval(20))
        #expect(!open.isOver && !open.isDismissed && open.dismissedAt == nil)
    }
}
