import CryptoKit
import Foundation
import Observation
import PeelCore

/// Setting up a server of the person's own and looking after it
/// (docs/server-setup.md): the line, the code that comes back, what is
/// approved, who else may use it, and renewing. Every step is kept before the
/// next begins (`ServerSetup`), so Peel can quit at any of them. The tunnel
/// is the app's: it says when the server answers (`connected`).
@MainActor @Observable
public final class ServerOwner {
    public private(set) var setup: ServerSetup?
    /// What the server offers, on screen to be approved.
    public private(set) var review: ServerSigning?
    public private(set) var working = false
    public private(set) var problem: String?

    @ObservationIgnored private let kept: any SecretItem
    @ObservationIgnored private let item: any SecretItem
    @ObservationIgnored private let keeper: any ApprovalKeeper
    /// The app's file, from the first step until the app is added at the last.
    @ObservationIgnored private let appFile: URL
    /// The server, while the tunnel to it runs.
    @ObservationIgnored private var link: (code: ServerCode, port: Int)?
    @ObservationIgnored private var closed = false

    /// The one whose items are kept under `id` (`ServerList`).
    public convenience init(_ profile: Profile, _ id: String) {
        self.init(kept: profile.server(id), item: profile.serverSetup(id), keeper: profile.serverOwner(id), appFile: profile.serverApp(id))
    }

    init(kept: any SecretItem, item: any SecretItem, keeper: any ApprovalKeeper, appFile: URL) {
        (self.kept, self.item, self.keeper, self.appFile) = (kept, item, keeper, appFile)
        do { setup = try read() } catch {
            problem = PeelError.noted(error, couldNot: String(localized: "read your server's setup", table: "Shared"))
        }
    }

    /// The setup kept here. One whose code went is what is left of a removal cut
    /// short: that is finished first, and until it can be, it is no setup.
    private func read() throws -> ServerSetup? {
        let found = try ServerSetup.read(item)
        guard found?.needsCode == false, try KeptServer.existing(in: kept)?.code == nil else { return found }
        try forget()
        return nil
    }

    /// The account closed: whatever is still under way changes nothing any more.
    public func close() {
        closed = true
        link = nil
        review = nil
    }

    private func change(_ body: (inout ServerSetup) throws -> Void) throws {
        guard !closed, var next = setup else { throw ServerProblem.notASetup }
        try body(&next)
        try next.write(to: item)
        setup = next
    }

    /// One thing at a time; what went wrong is said in `problem`. One that is
    /// tried again by itself leaves what was said until it goes right.
    @discardableResult private func work(again: Bool = false, _ body: () async throws -> Void) async -> Bool {
        guard !working, !closed else { return false }
        working = true
        if !again { problem = nil }
        defer { working = false }
        do {
            try await body()
            problem = nil
            return true
        } catch {
            if !closed { problem = PeelError.noted(error) }
            return false
        }
    }

    public func clearProblem() { problem = nil }

    // MARK: The line and the code

    /// What `app`'s file sets up; nil when it sets up none.
    public nonisolated static func serverFile(in file: Data, _ app: AppPackage) throws(ServerProblem) -> ServerFile? {
        try ServerFile(app: file, digest: app.digest)
    }

    /// Makes the keys and the line. The app is added at the end, from `file`.
    public func start(_ app: AppPackage, _ file: Data, sets up: ServerFile, at place: ServerPlace) throws {
        guard setup == nil, !closed, try read() == nil else { return }
        let mac = try KeptServer.read(in: kept).publicKey()
        var next = ServerSetup(package: app.package, file: up, place: place, owner: try keeper.make(), mac: mac)
        try keep(file, app, up, in: &next)
        try next.write(to: item)
        setup = next
        problem = nil
    }

    /// Whether `app` is this server's, with something new to approve first.
    public func hasNews(_ app: AppPackage, _ up: ServerFile?) -> Bool {
        guard let setup, let up else { return false }
        return app.package == setup.package && setup.hasNews(up)
    }

    /// The app's next version, `file`: whatever is new in it is approved before it is added.
    public func update(_ app: AppPackage, _ file: Data, sets up: ServerFile) throws {
        try change { setup in
            setup.update(to: up)
            try keep(file, app, up, in: &setup)
        }
        review = nil
        problem = nil
    }

    private func keep(_ file: Data, _ app: AppPackage, _ up: ServerFile, in setup: inout ServerSetup) throws {
        // The very file that was read: it is what goes in at the end.
        guard try Self.serverFile(in: file, app) == up else { throw ServerProblem.badFile }
        guard !app.isHere else { return setup.waitingApp = nil }
        try file.write(to: appFile, options: .atomic)
        setup.waitingApp = SHA256.hash(data: file).hex
    }

    /// The app's file, if it is still the one that was picked.
    public func waitingApp() throws -> Data {
        guard let file = try? Data(contentsOf: appFile), SHA256.hash(data: file).hex == setup?.waitingApp else {
            throw PeelError(String(localized: "The app's file is gone. Choose it again with Update app.", table: "Shared"))
        }
        return file
    }

    /// The app is there, from `file`: one picked while that went in still waits.
    /// Nil for one the person added just now, whichever waited.
    public func addedApp(_ file: Data? = nil) throws {
        if let file, SHA256.hash(data: file).hex != setup?.waitingApp { return }
        try change { $0.waitingApp = nil }
        try? FileManager.default.removeItem(at: appFile)
    }

    /// The code the server gave, kept for the tunnel once it is for the address that was typed.
    public func take(code text: String) throws {
        guard let code = ServerCode(text) else {
            throw PeelError(String(localized: "That is not a whole code. Copy it again.", table: "Shared"))
        }
        // The server never says what may be approved: this Mac does, with keys it made itself.
        guard code.approval == nil else { throw ServerProblem.notItsCode }
        try change { setup in
            try setup.take(codeFor: code.place)
            try KeptServer.read(in: kept).with(code: text).keep(in: kept)
        }
        review = nil
        problem = nil
    }

    /// Shows the line again: for a server that lost this Mac, or never answered.
    public func showLine() throws {
        try change { $0.askForCode() }
        review = nil
        problem = nil
    }

    /// Leaves an update. False when nothing was approved yet: then there is
    /// only the whole setup to leave (`forget`).
    public func cancel() throws -> Bool {
        var back = false
        try change { back = $0.cancel() }
        guard back else { return false }
        review = nil
        problem = nil
        try? FileManager.default.removeItem(at: appFile)
        return true
    }

    /// Forgets the server and the key it obeys.
    public func forget() throws {
        try keeper.delete()
        try item.delete()
        try? FileManager.default.removeItem(at: appFile)
        (setup, review, problem) = (nil, nil, nil)
    }

    /// Whether strut may have `code`: never before the person approved what
    /// that very server may do. One that was not set up here asks nobody.
    public func allows(_ code: ServerCode) -> Bool {
        setup.map { $0.approves(server: code.server, signKey: code.signKey) } ?? (problem == nil)
    }

    // MARK: Approving

    /// The server's objects now; nil while the tunnel is away.
    public func store() -> RunStore? {
        guard let setup, let link else { return nil }
        return link.code.store(for: setup, port: link.port)
    }

    private func reach() throws -> (code: ServerCode, store: RunStore) {
        guard let link, let store = store() else { throw ServerProblem.failed }
        return (link.code, store)
    }

    /// Only the server that was approved: nothing is signed for another here.
    private func approvedStore() throws -> RunStore {
        let (code, store) = try reach()
        guard allows(code), ![.line, .approve].contains(setup?.stage) else { throw ServerProblem.notASetup }
        return store
    }

    /// The tunnel closed.
    public func disconnected() { link = nil }

    /// The tunnel to `code`'s server is at `port`, whether or not it answers.
    public func opened(_ code: ServerCode, port: Int) { link = (code, port) }

    /// It does not answer: which of the two causes it is, nobody can tell from here.
    public func noAnswer() {
        guard let setup, setup.stage == .approve, !working, let place = ServerPlace(setup.place) else { return }
        problem = ServerProblem.noAnswer(place).description
    }

    /// The server answered: reads what there is to approve, or sends what it
    /// has yet to get. False when it has nothing ready, so to ask again soon.
    public func connected() async -> Bool {
        // What was signed for this very server goes first, whatever is on
        // screen: someone taken off the list is out only once it has it.
        if let setup, setup.hasUnsent, let link, allows(link.code), await !send() { return false }
        switch setup?.stage {
        case .approve where review == nil: return await readOffers()
        default: return await seeWhoIsOut()
        }
    }

    /// Whether everyone taken off the list is out. Someone is only once the
    /// server itself says it has the new list.
    private func seeWhoIsOut() async -> Bool {
        guard let setup, !setup.notOutYet.isEmpty else { return true }
        guard !working, let store = store(), let next = try? await setup.askingForList(on: store) else { return false }
        // Changed meanwhile: asked again.
        guard self.setup == setup, !working, next.notOutYet.isEmpty else { return false }
        return (try? change { $0 = next }) != nil
    }

    private func readOffers() async -> Bool {
        await work(again: true) {
            let (code, store) = try reach()
            guard let setup else { return }
            let review = try await setup.approval(on: store, server: code.server, signKey: code.signKey)
            // Another file or another server's code, or no more, meanwhile.
            guard self.setup == setup, link?.code == code, !closed else { return }
            self.review = review
        }
    }

    /// Touch ID, then all of it on the server. True once it is there.
    public func approve() async -> Bool {
        guard let review else { return false }
        return await work {
            try await sign(review, reason: String(localized: "approve what your server can do", table: "Shared"))
            self.review = nil
            try await sendAll()
        }
    }

    /// The same once more, for as long as the first time.
    public func renew() async -> Bool {
        await work {
            guard let setup else { throw ServerProblem.notASetup }
            let signing = try await setup.renewal(on: approvedStore())
            try await sign(signing, reason: String(localized: "renew what your server can do", table: "Shared"))
            try await sendAll()
        }
    }

    /// Lets in the Mac that showed `text`, as `name`.
    public func add(person text: String, name: String) async -> Bool {
        await work {
            guard let setup else { throw ServerProblem.notASetup }
            try await change(people: setup.adding(text, name: name))
        }
    }

    public func remove(_ person: ServerPerson) async -> Bool {
        await work {
            guard let setup else { throw ServerProblem.notASetup }
            if setup.hasEnded() { return try change { try $0.drop(person) } }
            try await change(people: setup.people.filter { $0.key != person.key })
        }
    }

    private func change(people: [ServerPerson]) async throws {
        guard let setup else { throw ServerProblem.notASetup }
        let signing = try await setup.approval(of: people, on: approvedStore())
        try await sign(signing, reason: String(localized: "change who can use your server", table: "Shared"))
        try await sendAll()
    }

    /// What `person` pastes in their own Peel.
    public func code(for person: ServerPerson) -> String? {
        guard let code = (try? KeptServer.existing(in: kept))?.code.flatMap(ServerCode.init) else { return nil }
        return try? code.text(for: person)
    }

    private func sign(_ signing: ServerSigning, reason: String) async throws {
        let before = setup
        let signed = try await signing.sign(with: keeper, reason: reason)
        // Locked, or another file picked, while it asked: signed for nothing.
        guard !closed, setup == before else { throw RunProblem.notConfirmed }
        try change { $0.keep(signed) }
    }

    /// Sends what is still to be sent, again as it is. True once all of it is there.
    @discardableResult public func send() async -> Bool { await work(again: true) { try await sendAll() } }

    private func sendAll() async throws {
        guard let setup else { return }
        let store = try reach().store
        try await setup.send(to: store) { key in try change { $0.noteSent(key) } }
    }

    /// A request approved on its store (`RunApprovals`).
    public func noteApproved(_ store: RunStore) { try? change { $0.noteApproved(store) } }

    /// The key it obeys, to approve its requests with.
    public var approvalKeeper: any ApprovalKeeper { keeper }
}
