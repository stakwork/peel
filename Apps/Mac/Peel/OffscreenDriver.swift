#if os(macOS)
import AgentKit
import PeelAgent
import AppKit
import PeelCore
import PeelUI
import WebKit

/// Runs a check script against Peel's own windows, offscreen only
/// (`Offscreen.drive`): events go into this app's own queue for its own
/// windows, never to the system; snapshots are drawn from the window's
/// views, never captured from the screen. Quits when the script ends, or
/// fails after `deadline` in all.
///
/// The script is JSON lines, one step each (blank and `//` lines skipped):
/// `{"select": "a chat's name"}` (or its chat id, or an app's id,
/// `WorkspaceApp.id`; sets the destination a click on its chat list row or rail button sets), `{"open": "send-sats"}` (what a button with no
/// shortcut opens; `"app-run-here"`, `"app-run-here-add"`, `"app-more"`, `"app-remove-here"`, `"app-publish"`, `"app-publish-next"` and `"app-publish-go"` for the app selected before), `{"page": "keys"}` (what follows is typed in the web page on screen), `{"key": "f", "mods": ["cmd"]}`, `{"type": "text"}`, `{"wait": 0.5}`,
/// `{"snapshot": "name"}`, `{"notification": "a chat's name"}` (a click on
/// the notification for its newest message from someone else).
///
/// For the list journeys (`scripts/journeys`): `{"probe": "name", "for": 2}`
/// records every message list each frame for that long while the steps
/// after it run, into `name.probe.json` (`ListProbe`); `{"thread":
/// "newest"}` (or `"visible"`, `"visible2"` for the second row in view, or
/// a row's index) opens a thread as its "N replies" does, `"from-threads"`
/// the first in the Threads list as its card does (`{"open": "threads"}`
/// shows that list), `{"close": "thread"}` closes it as its X does;
/// `{"note": "thread"}` (or `"focus"`, `"talk"`) logs the thread open (or
/// where the keys go, or the Talk call's home and where it stands);
/// `{"reveal": "replies"}` scrolls the chat up until its middle "N
/// replies" row is in view, a few rows below the top;
/// `{"appearance": "light"}` (or `"dark"`) sets the app's appearance;
/// `{"scroll": 600}` scrolls the chat's list up 600 points as a live scroll
/// by hand (`"in": "thread"` for the thread's, negative for down; `"steps":
/// 1` in one frame, a flick),
/// `{"overscroll": -80, "over": 0.3}` pushes the chat's list 80 points
/// past its end (positive past its top) over that long as a live scroll,
/// as an elastic drag does, then lets go and eases it back as AppKit's
/// rubber band does (over `"back"` seconds, 0.4 by default); `{"hover": 0}` puts the pointer on the chat's top
/// row in view, whole or in part (1 the next down, -1 the bottom one), as a mouse moved there
/// does; `{"scrollTo": 40}` until row 40 is at its top; `{"width": 760, "over":
/// 0.3}` resizes the window, as a drag would over that long; `{"jump": 150}`
/// goes to the 150th newest message, as a search match does (`{"jump":
/// {"older": 200, "below": "image"}}`: to the message under the newest
/// image older than the newest 200, a window made with the image not yet
/// loaded, so it sizes itself after the list is placed);
/// `{"expect": "search"}` notes the first search match as where a probe
/// should land; `{"signal": "send"}` writes `signal-send` in the out dir for
/// the script running the drive; `{"unread": "journeys"}` waits (up to 20 s)
/// until that chat has a message unread, as its sidebar row's count shows; `{"type": "text", "return": true}` types
/// and presses Return with no pause between. Each step is followed by
/// 0.3 s, or `"next"` seconds.
///
/// For the agent chat's journeys (`OffscreenAgent`): `{"agent": "seed",
/// "turns": 12}` puts an agent in place of the account's, in memory, with
/// that many earlier questions and answers, every fourth answer after a
/// tool row; `{"agent": "connect"}` keeps a placeholder key, as the Connect
/// panel's Connect does; `{"agent": "remove"}` removes it, as Account's
/// Remove does; `{"agent": "expand"}` opens the newest tool row in view,
/// as a click on its chevron does; `{"agent": "memory"}` opens a memory
/// beside the chat, as a click on a remembered fact does (its server a
/// stub that never answers), and `"memory-close"` closes it as its X does. `{"wheel": 40}` turns a mouse wheel one tick
/// over a list (`"in"`, the agent's by default): 40 points up, negative
/// for down, a scroll no gesture announces.
@MainActor
final class OffscreenDriver {
    private struct Step: Decodable {
        var select, open, notification, key, type, snapshot, link: String?
        var probe, thread, close, expect, signal, list, note, reveal, appearance, agent, unread, server: String?
        var mcp, name, url, token, proposal, approval, file, page, on: String?
        var mods: [String]?
        var wait, duration, scroll, overscroll, width, over, back, next, wheel: Double?
        var scrollTo, steps, hover, turns: Int?
        var jump: JumpTarget?
        var submit: Bool?

        enum CodingKeys: String, CodingKey {
            case select, open, notification, key, type, snapshot, link, probe, thread, close, expect, signal, note, reveal
            case appearance, agent, wheel, turns, unread, mcp, name, url, token, proposal, approval, file, server, page, on
            case mods, wait, scroll, overscroll, width, over, back, scrollTo, jump, steps, next, hover
            case list = "in", duration = "for", submit = "return"
        }
    }

    /// A `probe` running: its samples, a frame each, and the steps taken
    /// meanwhile, by seconds since it started.
    private struct Probe {
        /// A frame as read (`ListProbe.Capture`), with the model's rows and
        /// the target then; what the file holds is made from it at the end.
        struct Sample {
            let t: Double
            let width: Double
            let panelX: CGFloat?
            let lists: [ListProbe.Capture]
            let chatRows: [ChatRow]
            let threadRows: [ChatRow]
            let target: String?
        }
        struct Event: Encodable {
            let t: Double
            let step: String
        }
        let name: String
        let start: Date
        let end: Date
        var samples: [Sample] = []
        var events: [Event] = []
    }

    private struct Failure: Error, CustomStringConvertible { let description: String }

    /// The whole script's limit; `check-app.sh` stops the app a little after.
    static let deadline: Duration = .seconds(300)

    private let output: URL
    private let model: @MainActor () -> AppModel?
    /// See `offerKeyEquivalents`.
    private var keyEquivalents: Any?
    private var probe: Probe?
    /// The step of a `{"server": "do"}`, waiting for the person.
    private var doing: Task<Void, Never>?
    private var probeTimer: Timer?
    /// Held while a probe runs: the app is never active offscreen, and App
    /// Nap would otherwise stretch its timers to a few a second.
    private var probeActivity: NSObjectProtocol?
    /// The message a jump or search went to (its uuid), which a probe
    /// reports the place of.
    private var target: String?

    private init(output: URL, model: @escaping @MainActor () -> AppModel?) {
        self.output = output
        self.model = model
    }

    static func start(_ model: @escaping @MainActor () -> AppModel?) {
        guard let drive = Offscreen.drive else { return }
        let driver = OffscreenDriver(output: drive.output, model: model)
        let run = Task { await driver.run(drive.script) }
        Task {
            try? await Task.sleep(for: deadline)
            run.cancel()
        }
    }

    private func run(_ script: URL) async {
        var line = 0
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let lines = try String(contentsOf: script, encoding: .utf8).components(separatedBy: .newlines)
            try await until("the app to load", timeout: 30) { (self.model()?.phase).map { $0 != .loading } ?? false && self.main != nil }
            for text in lines {
                line += 1
                let text = text.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty, !text.hasPrefix("//") else { continue }
                // A link's key or a Peel Home link's code never reaches the log or a probe.
                let redacted = text.replacing(/(key|code)=[^&"\s]*/) { "\($0.output.1)=[redacted]" }
                Offscreen.log("drive: \(line): " + redacted)
                let step = try JSONDecoder().decode(Step.self, from: Data(text.utf8))
                if let probe {
                    // As the log has it, and never what is typed.
                    let event = Probe.Event(t: Date.now.timeIntervalSince(probe.start), step: step.type == nil ? redacted : "type")
                    self.probe?.events.append(event)
                }
                try await perform(step)
                try await Task.sleep(for: .seconds(min(step.next ?? 0.3, 60)))
                if step.key != nil || step.type != nil { Offscreen.log("drive: \(line): focus \(focus)") }
            }
            // A probe still running records to its end.
            while let probe, Date.now < probe.end { try await Task.sleep(for: .milliseconds(50)) }
            try finishProbe()
            let services = NSApp.mainMenu?.items.contains { $0.submenu?.items.contains { $0.submenu?.title == "Services" } ?? false }
            Offscreen.log("drive: Services menu \(services == true ? "present" : "none")")
            Offscreen.log("drive: done; snapshots in \(output.path)")
        } catch is CancellationError {
            Offscreen.log("drive: failed at line \(line): over the \(Self.deadline) deadline")
        } catch {
            Offscreen.log("drive: failed at line \(line): \(error)")
        }
        NSApp.terminateFromTask()
    }

    private var main: NSWindow? { NSApp.windows.first { $0.isVisible && $0.canBecomeMain } }

    /// Where keys go now and the text there, so a key that did nothing shows.
    /// An open panel or menu that takes keys, as after the click that opened it.
    private var keyPanel: NSWindow? {
        NSApp.windows.first { $0 is FloatingWindow && $0.isVisible && $0.canBecomeKey }
    }

    private var focus: String {
        guard let responder = (keyPanel ?? NSApp.keyWindow ?? main)?.firstResponder else { return "none" }
        // Never what a secure field holds.
        if "\(type(of: responder))".contains("Secure") { return "\(type(of: responder))" }
        let text = (responder as? NSText)?.string ?? (responder as? NSControl)?.stringValue
        return "\(type(of: responder))" + (text.map { " \"\($0.prefix(60))\"" } ?? "")
    }

    private func perform(_ step: Step) async throws {
        if let seconds = step.wait {
            try await Task.sleep(for: .seconds(min(seconds, 60)))
        } else if let name = step.select {
            try select(name)
        } else if let name = step.open {
            try open(name)
        } else if let name = step.notification {
            try await notification(name)
        } else if let key = step.key {
            try post(key, modifiers: try modifiers(step.mods ?? []))
        } else if step.page != nil {
            // `{"page": "keys"}`: what is typed next goes to the web page on screen, as after a click in it.
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }), let view = window.contentView,
                  let web = webViews(in: view).first, window.makeFirstResponder(web) else { throw Failure(description: "no page to type in") }
        } else if let link = step.link {
            // As macOS hands Peel a `peel://` link it was opened with.
            // Through SwiftUI's own delegate, which hands it to `AppDelegate`.
            guard let url = URL(string: link), let open = NSApp.delegate?.application(_:open:) else {
                throw Failure(description: "no link to open")
            }
            open(NSApp, [url])
            Offscreen.log("drive: opened a \(url.scheme ?? "") link")
        } else if let text = step.type {
            for character in text { try post(String(character), modifiers: []) }
            if step.submit == true { try post("return", modifiers: []) }
        } else if let name = step.snapshot {
            try await snapshot(name)
        } else if let name = step.probe {
            try startProbe(name, for: step.duration ?? 1)
        } else if let which = step.thread {
            try openThread(which)
        } else if step.close == "thread" {
            // As the thread's X and Escape do.
            ThreadPanel.closing { model()?.closeThread() }
        } else if let points = step.scroll {
            try await scroll(by: points, in: step.list ?? "chat", steps: step.steps)
        } else if let points = step.overscroll {
            try await overscroll(by: points, in: step.list ?? "chat", over: step.over ?? 0.3, back: step.back ?? 0.4)
        } else if let index = step.hover {
            try hover(row: index, in: step.list ?? "chat")
        } else if let what = step.agent {
            try await agent(what, step)
        } else if let what = step.mcp {
            try await mcp(what, step)
        } else if let what = step.server {
            try await server(what, step)
        } else if let what = step.proposal {
            try await proposal(what)
        } else if let what = step.approval {
            try approval(what)
        } else if let points = step.wheel {
            try wheel(by: points, in: step.list ?? "agent")
        } else if let row = step.scrollTo {
            try await scroll(toRow: row, in: step.list ?? "chat")
        } else if let width = step.width {
            try await resize(to: width, over: step.over ?? 0)
        } else if let target = step.jump {
            try await jump(target)
        } else if step.expect == "search" {
            try await until("search matches", timeout: 10) { !(self.model()?.search?.matches.isEmpty ?? true) }
            target = model()?.search?.matches.first?.uuid
        } else if let name = step.appearance {
            // The whole app's, as System Settings' Appearance would change it.
            guard let appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua) else {
                throw Failure(description: "no appearance \(name)")
            }
            NSApp.appearance = appearance
            Offscreen.log("drive: appearance \(name)")
        } else if step.reveal == "replies" {
            guard let rows = model()?.chatRows else { throw Failure(description: "no account open") }
            let threads = rows.indices.filter { rows[$0].summary != nil }
            guard !threads.isEmpty else { throw Failure(description: "no N replies row") }
            let row = threads[threads.count / 2]
            try await scroll(toRow: max(row - 3, 0), in: "chat")
            Offscreen.log("drive: replies row \(row) in view")
        } else if let what = step.note {
            switch what {
            case "thread":
                let open = model()?.openThread.map { "open in \($0.chat.prefix(12))" } ?? "none open"
                Offscreen.log("drive: thread \(open)")
            case "talk":
                Offscreen.log("drive: talk \(model()?.talk.note ?? "no model")")
            default:
                Offscreen.log("drive: focus \(focus)")
            }
        } else if let name = step.unread {
            let (model, chat) = try chat(named: name)
            try await until("a message unread in \(name)", timeout: 20) { model.readStates[chat]?.unread ?? 0 > 0 }
            Offscreen.log("drive: \(chat.prefix(12)) has \(model.readStates[chat]?.unread ?? 0) unread")
        } else if let name = step.signal {
            guard !name.isEmpty, !name.contains("/") else { throw Failure(description: "a signal's name is a plain word") }
            try Data().write(to: output.appendingPathComponent("signal-\(name)"))
        } else {
            throw Failure(description: "no action in this step")
        }
    }

    /// `apps-seed`'s apps, as strut's `GET /apps` lists them: one of the
    /// person's own and two peers', so Apps shows its choice.
    private static let sampleApps: [(peer: String?, entry: [String: AgentKit.JSONValue])] = [
        (nil, ["name": "meal-planner", "title": "Meal planner", "icon": "utensils", "activeVersion": "v3",
               "description": "This week's dinners and the shopping list they need."]),
        ("stakwork", ["name": "benchmarks", "title": "Benchmark board", "icon": "flask-conical", "activeVersion": "v14",
                      "live": "r3", "description": "Scores for every agent run against the eval suites, by attempt."]),
        ("stakwork", ["name": "openhealth", "title": "OpenHealth", "icon": "heart", "activeVersion": "v9",
                      "description": "Lab results, wearables and visits on one timeline."]),
        ("stakwork", ["name": "tweets", "title": "Tweet drafts", "icon": "layout-dashboard", "activeVersion": "v2",
                      "description": "Drafts from the week's merged PRs, ready to review and post."]),
        ("acme", ["name": "invoices", "title": "Invoices for every customer visit this quarter", "icon": "receipt",
                  "activeVersion": "v6", "warnings": 2,
                  "description": "Customers, visits and invoices for an HVAC business, with reminders for the ones still unpaid after thirty days."]),
        ("acme", ["name": "visits", "title": "Field visits", "activeVersion": "v1"]),
    ]

    /// The selection a click on the chat's sidebar row makes.
    private func select(_ name: String) throws {
        if let model = model(), name == model.agent?.name {
            // The agent's own row in Direct messages.
            model.destination = .agent
            Offscreen.log("drive: selected the agent chat")
            return
        }
        if let model = model(), let app = model.apps.first(where: { $0.id == name }) {
            // An app in Apps: one of yours by its name, a peer's by `@<peer>/<name>`,
            // a linked Stadeum server's by `box:<server>#<name>`.
            model.destination = .showing(app)
            Offscreen.log("drive: selected the app \(app.id)")
            return
        }
        let (model, chat) = try chat(named: name)
        model.destination = .chat(chat)
        Offscreen.log("drive: selected \(chat.prefix(12))")
    }

    /// The open account and the chat with this name, as its sidebar row shows
    /// it, or this chat id (the agent's contact shares the agent's name).
    private func chat(named name: String) throws -> (AppModel, String) {
        guard let model = model() else { throw Failure(description: "no account open") }
        guard let chat = model.conversations.first(where: { $0.name == name || $0.chat == name })?.chat else {
            throw Failure(description: "no chat named \(name)")
        }
        return (model, chat)
    }

    /// A click on the notification for the newest message someone else sent
    /// in the chat's timeline, as `Notifier` passes it on (offscreen, Peel
    /// does not come to the front).
    private func notification(_ name: String) async throws {
        let (model, chat) = try chat(named: name)
        guard let storage = model.engine?.storage else { throw Failure(description: "no account open") }
        var newest: Message?
        for try await timeline in storage.timeline(in: chat) {
            newest = timeline.messages.last { !$0.fromMe }
            break
        }
        model.openFromNotification(chat, messageID: newest?.id)
        Offscreen.log("drive: notification for \(chat.prefix(12)), message \(newest?.id.map(String.init) ?? "none")")
    }

    /// A server's requests (`RunApprovals`), as their controls do:
    /// `{"approval": "approve"}` and `"decline"` are the request's buttons;
    /// `"present"` has Touch ID say yes from here on (no until then).
    private func approval(_ what: String) throws {
        guard let approvals = model()?.runApprovals else { throw Failure(description: "no account open") }
        switch what {
        case "present": Offscreen.isPresent = true
        case "approve": approvals.approve()
        case "decline": approvals.decline()
        default: throw Failure(description: "no approval step \(what)")
        }
        Offscreen.log("drive: approval \(what)")
    }

    /// Account › Connections (`ConnectionsSection`), as its controls do:
    /// `{"mcp": "open"}` opens Account at it; `{"mcp": "add", "name": …,
    /// "url": …, "token": …}` is Add MCP server's form submitted;
    /// `test`, `remove` (confirmed) and `assistant-off` / `assistant-on`,
    /// `jobs-off` / `jobs-on` act on the server `name`.
    private func mcp(_ what: String, _ step: Step) async throws {
        guard let model = model() else { throw Failure(description: "no account open") }
        let name = step.name ?? ""
        switch what {
        case "open":
            model.openAccount(.connections)
        case "add":
            guard let url = step.url.flatMap(URL.init(string:)) else { throw Failure(description: "mcp add needs a url") }
            if let problem = await model.addMCPServer(name: name, url: url, key: step.token ?? "") {
                throw Failure(description: problem)
            }
        case "test": await model.testMCPServer(name)
        case "remove": await model.removeMCPServer(name)
        case "assistant-off", "assistant-on": model.setGrant(name, assistant: what.hasSuffix("on"))
        case "jobs-off", "jobs-on": model.setGrant(name, jobs: what.hasSuffix("on"))
        default: throw Failure(description: "no mcp step \(what)")
        }
        Offscreen.log("drive: mcp \(what) \(name)")
    }

    /// Account › Connections › Private server (`ServerSection`): `{"server":
    /// "key"}` opens the form there and logs this Mac's key, `"add"` submits the
    /// form with the code in the file `url`, `"app"` picks the app's file
    /// `url` in Add app… (All apps', while it shows), `"app-add"` its Add, `"app-server"` presses Add app… for the app the code names, `"app-offered"` waits up to two minutes for Peel to offer it by itself, `"ready"` waits up to two minutes for strut, `"open"` its Open, `"remove"` its Remove once confirmed.
    /// One set up from here (`ServerSetupViews`): `"set-up"` picks the app's file `url`,
    /// `"start"` types the address `name` and writes the line to the file `file`, `"code"` pastes
    /// the code in the file `url`, `"review"` waits up to two minutes for what there is to approve,
    /// `"approve"`, `"renew"`, `"line"` (Show the line, written to `file` when given), `"cancel"`, `"details"` opens what an approval covers, `"person-add"` and `"person-close"` its form, `"person"` lets in the Mac whose key is in the file
    /// `url` as `name`, `"person-code"` writes their code to `file`, `"person-remove"` takes `name` out, `"done"` waits for the app.
    /// The assistant looking closer (`ServerLookViews`): `"look"` waits up to two minutes for the
    /// question, `"look-allow"` and `"look-decline"` are its buttons, `"look-hour"` waits for the hour, `"look-stop"` ends it.
    /// Its asking for a change: `"do"` runs strut's step for it with the JSON in the file `url`, up to
    /// where the request can be read (then `approval`), and `"do-done"` waits for what the step answers.
    /// With several, `on` names the one a step is for; else it is the last. `"add"` with
    /// `on` is its New code, `"use"` its Use here; `name` is what `"add"` and `"code"` call it.
    private func server(_ what: String, _ step: Step) async throws {
        guard let model = model() else { throw Failure(description: "no account open") }
        let servers = model.servers
        func named() throws -> ServerState? {
            guard let on = step.on else { return nil }
            guard let one = servers.all.first(where: { $0.name == on }) else { throw Failure(description: "no server \(on)") }
            return one
        }
        func the() throws -> ServerState {
            guard let one = try named() ?? servers.all.last else { throw Failure(description: "no server") }
            return one
        }
        func took(_ taken: AppModel.CodeTaken) -> String? {
            let asked = taken.asked
            return asked.problem ?? (asked.naming ? "the name is taken" : nil)
        }
        let file = step.url.map { URL(filePath: $0) }
        switch what {
        case "key":
            model.openAccount(.connections)
            servers.adding = true
            model.prepareServer()
            Offscreen.log("drive: server key \(servers.publicKey ?? "none")")
        case "ready":
            for _ in 0..<480 where model.memoryServer == nil { try await Task.sleep(for: .milliseconds(250)) }
            guard model.memoryServer != nil else { throw Failure(description: "strut did not start") }
        case "add":
            guard let file else { throw Failure(description: "server add needs a url") }
            if let problem = took(model.addServer(try String(contentsOf: file, encoding: .utf8), name: step.name, for: try named())) { Offscreen.log("drive: code problem \(problem)") }
        case "app":
            guard let file else { throw Failure(description: "server app needs a url") }
            await model.readApp(file, from: model.destination == .apps ? .apps : .server(try the().id))
            if let problem = model.addingApp.problem { Offscreen.log("drive: app problem \(problem)") }
            Offscreen.log("drive: app \(model.addingApp.app?.package ?? "none") \(model.addingApp.app?.digest ?? "")")
        case "app-server", "app-offered":
            if what == "app-server" { await model.readServerApp(try the()) } else {
                for _ in 0..<480 where model.addingApp.app == nil && model.addingApp.problem == nil { try await Task.sleep(for: .milliseconds(250)) }
            }
            Offscreen.log("drive: app \(model.addingApp.app?.package ?? "none") \(model.addingApp.app?.digest ?? "")\(model.addingApp.problem.map { " · \($0)" } ?? "")")
        case "app-add":
            let added = await model.addApp()
            Offscreen.log("drive: app \(added ? "added" : "not added: \(model.addingApp.problem ?? "no app to add")")")
        case "open":
            guard let page = model.appPage(of: try the()) else { throw Failure(description: "the server has no app") }
            model.destination = .app(peer: nil, name: page.name)
        case "remove": await model.removeServer(try the())
        case "use": await model.useApp(on: try the())
        case "set-up":
            guard let file else { throw Failure(description: "server set-up needs a url") }
            model.openAccount(.connections)
            await model.readApp(file, from: .setUp)
            if let problem = model.addingApp.problem { Offscreen.log("drive: app problem \(problem)") }
        case "start":
            if let problem = model.startServer(at: step.name ?? "") { throw Failure(description: problem) }
            if let out = step.file { try the().owner?.setup?.line?.write(toFile: out, atomically: true, encoding: .utf8) }
        case "code":
            guard let file else { throw Failure(description: "server code needs a url") }
            if let problem = took(model.takeServerCode(try String(contentsOf: file, encoding: .utf8), name: step.name, for: try the())) { Offscreen.log("drive: code problem \(problem)") }
        case "review":
            let one = try the()
            for _ in 0..<480 where one.owner?.review == nil { try await Task.sleep(for: .milliseconds(250)) }
        case "done":
            let one = try the()
            for _ in 0..<480 where one.owner?.setup.map({ $0.stage != .done }) == true || one.status != .connected { try await Task.sleep(for: .milliseconds(250)) }
        case "approve": Offscreen.log("drive: approved \(await model.asServerOwner(try the()) { await $0.approve() })")
        case "renew": Offscreen.log("drive: renewed \(await model.asServerOwner(try the()) { await $0.renew() })")
        case "line":
            model.showServerLine(try the())
            if let out = step.file { try the().owner?.setup?.line?.write(toFile: out, atomically: true, encoding: .utf8) }
        case "look":
            for _ in 0..<480 where model.runApprovals.look == nil { try await Task.sleep(for: .milliseconds(250)) }
            guard model.runApprovals.look != nil else { throw Failure(description: "nothing asked to look") }
        case "look-allow": model.runApprovals.look?.allow()
        case "look-decline": model.runApprovals.look?.decline()
        case "look-hour":
            let looks = try the().run.looks
            for _ in 0..<40 where looks.hour == nil { try await Task.sleep(for: .milliseconds(250)) }
            Offscreen.log("drive: hour \(looks.hour == nil ? "none" : "open"), \(looks.question?.problem ?? "no problem")")
        case "look-stop": try the().run.looks.stop()
        case "do":
            guard let file, let strut = model.memoryServer else { throw Failure(description: "server do needs a url and strut") }
            let change = try JSONValue(parsing: String(contentsOf: file, encoding: .utf8))
            doing = Task {
                do { Offscreen.log("drive: do \(try await strut.run(step: "server/do", change).jsonString)") } catch { Offscreen.log("drive: do failed: \(error)") }
            }
            for _ in 0..<80 {
                if case .asking = model.runApprovals.stage { break }
                try await Task.sleep(for: .milliseconds(250))
            }
        case "do-done": await doing?.value
        case "cancel": model.leaveServerUpdate(try the())
        case "person-add": try the().addingPerson = true
        case "person-close": try the().addingPerson = false
        case "details": try the().showingDetails.toggle()
        case "person":
            guard let file, let name = step.name else { throw Failure(description: "server person needs a url and a name") }
            let key = try String(contentsOf: file, encoding: .utf8)
            Offscreen.log("drive: let in \(await model.asServerOwner(try the()) { await $0.add(person: key, name: name) })")
        case "person-code", "person-remove":
            guard let owner = try the().owner, let person = owner.setup?.people.first(where: { $0.name == step.name }) else { throw Failure(description: "no such person") }
            if what == "person-remove" {
                Offscreen.log("drive: taken out \(await model.asServerOwner(try the()) { await $0.remove(person) })")
            } else if let out = step.file { try owner.code(for: person)?.write(toFile: out, atomically: true, encoding: .utf8) }
        default: throw Failure(description: "no server step \(what)")
        }
        guard !servers.all.isEmpty else { return Offscreen.log("drive: server \(what), none") }
        for one in servers.all {
            let stage = one.owner?.setup.map { " · \($0.stage)" } ?? ""
            let problem = one.problem ?? one.owner?.problem
            Offscreen.log("drive: server \(what), \(one.name), \(one.status), \(one.app?.package ?? "no app")\(stage)\(problem.map { " · \($0)" } ?? "")")
        }
    }

    /// What a click on a button with no shortcut opens: `send-sats`, the
    /// open chat's Send sats panel (its composer's bolt); `account`, the
    /// Account screen (the menu's Account…); `message-menu`, the ••• menu of
    /// the open chat's newest row from someone else; `payments`, the Payments screen;
    /// `automations`, the Automations page; `segments`, the Segments page; `automations-setup`, its Set up
    /// (the Connect panel) while no model is connected; `system-open`,
    /// `system-switch` and `system-run-now`, the first system automation
    /// picked in the column, its switch and its Run now; `agent-connect`, the agent chat's Connect panel; `agent-settings`,
    /// its gear (Account at Peel agent); `agent-view`, the first View in its
    /// newest earlier reply; `agent-sent-view`, View on its newest send row;
    /// `device-allow`, Allow once on a card in
    /// the agent's DM; `request-rows`, every device request's row opened; `agent-revoke`, Account's first Revoke;
    /// `agent-remove-key`, Account's Remove key once confirmed;
    /// `agent-set-up`, the agent chat's Set up or Try again (its own account);
    /// `agent-rows`, every tool row's chevron; `agent-memory`, the first fact
    /// in the newest memory row (its panel beside the chat); `resume-history`,
    /// Resume on the chat list's paused restore; `brain-this-mac`, Account ›
    /// Brain's Use this Mac when where Peel Home is could not be read;
    /// `home-move`, `home-ping`, `home-copy`, its Peel Home moves; `account-<category>`, that row in Account's
    /// categories (`account-dictation`); `connection`, the rail's connection dot's status panel;
    /// `connection-check`, its check/reconnect action; `chats`, the rail's
    /// Chats; `chat-list`, the chat list's toggle (⌃⌘S); `chat-search`, its
    /// search; `mentions` and `threads`, those pages, as Chats' ••• opens them; `page-pin-<page>`, the pin in Mentions' or Threads' header (a row above the chats); `apps`, the rail's
    /// Apps (the app last open, or the store); `store`, Apps' column's All
    /// apps; `favorite`, the open app's star; `apps-refresh`, the store's Refresh; `apps-seed`, sample apps in memory; `app-versions`, the
    /// open app's version chip (its menu); `app-make-live`, Make live for the
    /// newest version waiting, as its panel's button; `box-link`, Link on a
    /// box's question (`BoxLinkConfirm`); `box-open` and `box-forget`, the
    /// first linked box's Open and its Forget once confirmed (Account ›
    /// Connections' `BoxesSection`); `box-talk`, Talk to Jamie on the first
    /// linked box that takes calls, as its row's button starts it (the Talk
    /// window not opened); `box-card`, Open on a deliverable on a
    /// linked box in the open chat's newest row with one (`AppModel.openOnBox`).
    private func open(_ name: String) throws {
        guard let model = model() else { throw Failure(description: "no account open") }
        switch name {
        case "connection":
            model.showingConnection = true
        case "connection-check":
            Task { await model.checkConnection() }
        case "send-sats":
            guard case .chat(let chat) = model.destination else { throw Failure(description: "no chat open") }
            model.sendingSats = .chat(chat)
        case "account":
            // What Account… (⌘,) sets; a menu's key equivalent does not reach an app never active.
            model.destination = .account
        case let name where name.hasPrefix("account-"):
            // A row in Account's categories: `account-dictation`.
            guard let page = AccountPage.allCases.first(where: { "account-\($0)" == name }) else {
                throw Failure(description: "no Account category \(name)")
            }
            model.openAccount(page)
        case "chats":
            // What the rail's Chats sets: the chat last open.
            model.openChats()
        case "payments":
            // What the rail's Payments sets.
            model.destination = .payments
        case "mentions":
            // What Chats' ••• Mentions (or its pinned row) sets.
            model.destination = .mentions
        case "threads":
            // What Chats' ••• Threads (or its pinned row) sets.
            model.destination = .threads
        case "automations":
            // What the rail's Automations sets.
            model.destination = .automations
        case "segments":
            // What the rail's Segments sets.
            model.destination = .segments
        case "authenticator":
            // What the rail's Authenticator sets.
            model.destination = .authenticator
        case "apps":
            // What the rail's Apps does: the app last open there, or the store.
            model.openApps()
        case "store":
            // Apps' column's All apps: the store.
            model.destination = .apps
        case "chat-list":
            // The chat list's toggle beside the window's buttons (⌃⌘S).
            let defaults = UserDefaults.standard
            defaults.set(!defaults.bool(forKey: "chatListHidden"), forKey: "chatListHidden")
        case "chat-search":
            // The chat list's search button (or ⌘F with no chat open).
            model.sidebarSearchFocus += 1
        case let name where name.hasPrefix("page-pin-"):
            // The pin in a page's header: `page-pin-mentions`, a row above the chats.
            let key = String(name.dropFirst("page-pin-".count))
            guard let page = PeelPage(rawValue: key), PeelPage.inChats.contains(page) else {
                throw Failure(description: "no page \(key) to pin above the chats")
            }
            model.setPagePinned(key, !model.isPagePinned(key))
        case "apps-refresh":
            // Apps' header Refresh: the person's own and every linked server's.
            model.refreshApps()
        case "apps-seed":
            // Apps in memory, read as a listing through strut is.
            model.localApps.apps = WorkspaceApp.byTitle(Self.sampleApps.compactMap { app in
                WorkspaceApp(peer: app.peer, entry: Data(AgentKit.JSONValue.object(app.entry.merging(["pinned": .bool(true)]) { $1 }).jsonString.utf8))
            })
        case "app-versions", "app-make-live":
            // The open app's version chip: its menu, read from strut as the header reads it;
            // or the Make live panel's button, for the newest version waiting.
            guard case .app(nil, let appName) = model.destination, let app = model.app(peer: nil, name: appName),
                  let server = model.memoryServer, let presenter = model.mainPresenter as? MenuPresenter, let window = main
            else { throw Failure(description: "none of your apps open on a running strut") }
            let opens = name == "app-versions"
            Task {
                guard let versions = try? await AutomationsClient(server: server).versions(of: appName) else {
                    return Offscreen.log("drive: the app's versions could not be read")
                }
                if opens {
                    let entries = AppVersionsControl.menu(versions, shown: versions.active, preview: { _ in }) { target, done in
                        Task { await model.makeLive(app, target, done: done) }
                    }
                    presenter.show(entries, at: CGPoint(x: window.frame.maxX - 200, y: window.frame.maxY - 70), in: window,
                                   source: AppVersionsControl.source)
                } else if let waiting = versions.newestWaiting {
                    await model.makeLive(app, .version(waiting), done: "\(waiting) is live")
                }
            }
        case "app-more":
            // The open app's ••• menu.
            guard case .app(nil, let name) = model.destination, let menu = model.app(peer: nil, name: name).flatMap(model.moreMenu),
                  let presenter = model.mainPresenter as? MenuPresenter, let window = main else { throw Failure(description: "no app open with a menu") }
            presenter.show(menu, at: CGPoint(x: window.frame.maxX - 200, y: window.frame.maxY - 70), in: window, source: "app-more")
        case "app-run-here", "app-run-here-add", "app-remove-here":
            // The open app's Run on this Mac (a linked server's), then Add in its panel; or the
            // copy here's Remove from this Mac, once confirmed. Each logs how it ended.
            let adding = model.addingApp
            Task {
                switch (name, model.destination) {
                case ("app-run-here", .boxApp(let box, let app)?):
                    guard let link = model.boxes.links.first(where: { $0.url == box }), let app = model.boxes.app(on: box, name: app),
                          model.offersToRunHere(app, on: link) else { return Offscreen.log("drive: no Run on this Mac") }
                    await model.readApp(app, on: link)
                case ("app-run-here-add", _): await model.addApp()
                case (_, .app(nil, let app)?): if let app = model.app(peer: nil, name: app) { await model.removeApp(app) }
                default: return Offscreen.log("drive: no app open for \(name)")
                }
                Offscreen.log("drive: \(name) \(adding.app?.package ?? "none here") \(adding.problem ?? "no problem"), showing \(model.destination.map { "\($0)" } ?? "nothing"), listed \(model.apps.map(\.id))")
            }
        case "app-publish", "app-publish-next", "app-publish-go":
            // The open app's Publish (yours), its panel's next server, then Publish in it. Each logs how it ended.
            guard case .app(nil, let appName) = model.destination, let app = model.app(peer: nil, name: appName) else { throw Failure(description: "none of your apps open") }
            let publishing = model.publishing, servers = model.publishServers(app)
            Task {
                let at = servers.firstIndex { $0 == publishing.link } ?? -1
                if name == "app-publish-go" {
                    await model.publishApp()
                } else {
                    guard let link = name == "app-publish" ? servers.first : servers.dropFirst(at + 1).first else { return Offscreen.log("drive: no server to publish to") }
                    await model.readPublish(app, to: link)
                }
                Offscreen.log("drive: \(name) \(publishing.link?.title ?? "done") \(publishing.plan.map { "\($0)" } ?? "no plan") \(publishing.problem ?? "no problem"), showing \(model.destination.map { "\($0)" } ?? "nothing"), listed \(model.apps.map(\.id))")
            }
        case "favorite":
            // The open app's star, in its header: yours, a peer's or a linked Stadeum server's.
            let shown: WorkspaceApp? = switch model.destination {
            case .app(let peer, let name)?: model.app(peer: peer, name: name)
            case .boxApp(let box, let name)?: model.boxes.app(on: box, name: name)
            default: nil
            }
            guard let app = shown else { throw Failure(description: "no app open") }
            model.setPinned(app, !model.isPinned(app))
        case "automations-setup":
            // The Automations page's Set up, while no model is connected.
            model.agentConnectFrom = .automations
        case "system-open", "system-switch", "system-run-now":
            guard let automation = model.automations.system.first else { throw Failure(description: "no system automation") }
            switch name {
            case "system-open": model.openedAutomation = automation.id
            case "system-switch": Task { await model.setAutomation(automation, enabled: !automation.enabled) }
            default: Task { await model.runAutomationNow(automation) }
            }
        case "message-menu":
            // A click on More over the open chat's newest row from someone else.
            guard case .chat(let chat) = model.destination, let presenter = model.mainPresenter as? MenuPresenter, let window = main,
                  let row = model.chatRows.last(where: { $0.kind == .message && !$0.message.fromMe && !$0.message.deleted })
            else { throw Failure(description: "no message from someone else in an open chat") }
            let entries = MessageMenu.entries(for: row, composer: .chat(chat), model: model, offersBoost: row.canBoost)
            presenter.show(entries, at: CGPoint(x: window.frame.midX, y: window.frame.midY), in: window, source: row.id)
        case "agent-connect":
            // The agent chat's Connect: on its intro's card, or in its DM's composer place.
            model.agentConnectFrom = model.agentChat == nil ? .chat : .dm
        case "agent-settings":
            // The agent chat header's gear.
            model.openAccount(.assistant)
        case "resume-history":
            // Resume on the sidebar's "Restore paused".
            Task { await model.resumeHistory() }
        case "agent-view":
            // A click on the first View in the agent's newest reply.
            let reply = model.agent?.turns.last { $0.author == .agent }?.text ?? ""
            let link = MessageMarkup.spans(in: reply).lazy.compactMap { span -> URL? in
                guard case .namedLink(let url) = span.kind, AgentMessageLink(url) != nil else { return nil }
                return url
            }.first
            guard let link else { throw Failure(description: "no View link in the agent's reply") }
            _ = model.openAgentLink(link)
        case "agent-sent-view":
            // A click on View in the newest tool row that sent a message.
            let summaries = model.agent?.turns.flatMap(\.tools).compactMap(\.summary) ?? []
            guard let url = summaries.lazy.reversed().compactMap({ AgentMessageLink(summary: $0)?.url }).first else {
                throw Failure(description: "no sent message in the agent chat")
            }
            _ = model.openAgentLink(url)
        case "request-rows":
            // A click on every device request's row in the open chat, a group of reads' too.
            for row in model.chatRows where row.agentRequest != nil {
                AgentDisclosures(rowID: row.id, rows: model.agentOpenRows).open(row.reads == nil ? "request" : "reads").set(true)
            }
        case "device-allow":
            // A click on Allow once on a card waiting in the agent's DM.
            guard let chat = model.agentChat, let id = model.waitingCards[chat]?.keys.first else {
                throw Failure(description: "no card waiting in the agent's DM")
            }
            model.macAgent.deviceCards.answer(id, .allowOnce)
        case "agent-revoke":
            // Account › Peel agent: the first "Always allowed" row's Revoke.
            guard let agent = model.agent, let rule = agent.approvalRules.first else {
                throw Failure(description: "no always-allowed rule")
            }
            try agent.revoke(rule)
        case "agent-remove-key":
            // Account › Peel agent: Remove, then its confirm.
            try model.agent?.removeKey()
        case "box-link":
            guard model.boxes.asking != nil else { throw Failure(description: "no box link waiting") }
            model.boxes.accept()
            model.openAccount(.connections)
        case "stadeum-sign-in":
            // Yes on the card of a `peel://stadeum/signin` link, to sign in or to link.
            guard model.stadeumSignIn.accept() != nil else { throw Failure(description: "no sign-in waiting") }
        case "box-talk":
            // Talk to Jamie on the first linked box whose Jamie takes calls, as its row's button does
            // (the Talk window is not opened: `{"note": "talk"}` logs where the call stands).
            guard let home = model.boxes.talkHomes.first else { throw Failure(description: "no linked box takes calls") }
            model.talk.talk(to: home)
        case "box-open", "box-forget":
            guard let box = model.boxes.links.first else { throw Failure(description: "no box linked") }
            if name == "box-forget" {
                model.boxes.forget(box)
            } else {
                Task { if let page = await model.boxes.page(of: box) { model.web.open(box: page) } }
            }
        case "box-card":
            // Open (an app's confirm taken) on the first deliverable on a linked box in the newest row with one.
            guard let artifact = model.chatRows.reversed().flatMap(\.agentArtifacts)
                    .first(where: { $0.handle?.link(in: model.boxes.links) != nil }), let handle = artifact.handle,
                  model.openOnBox(handle, title: artifact.title)
            else { throw Failure(description: "no deliverable on a linked box in the open chat") }
        case "agent-set-up":
            // The agent chat's Set up (or Try again): its own account.
            guard model.agentSetUp.action != nil else { throw Failure(description: "nothing to set up: \(model.agentSetUp.line)") }
            model.setUpAgent()
        case "brain-this-mac":
            // Account › Peel Home's Use this Mac, when where Peel Home is could not be read.
            try model.useThisMac()
        case "home-move":
            // Account › Peel Home: Move (or Move back) on the Peel Home link waiting.
            guard model.homeLink != nil else { throw Failure(description: "no Peel Home link waiting") }
            model.moveHome()
        case "home-ping":
            model.pingHomeAgain()
        case "home-copy":
            // Account › Peel Home: Turn off Peel Home, then its confirm.
            try model.useThisMacCopy()
        case "agent-rows":
            // A click on every tool row's chevron.
            if let agent = model.agent { model.agentOpenRows.openTools(of: agent) }
        case "agent-memory":
            // A click on the first fact the newest Remembered row shows.
            let rows = model.agent?.turns.flatMap(\.tools).compactMap { tool in
                tool.row.flatMap { MemoryResult(tool: tool.name, row: $0, input: tool.input) }
            } ?? []
            guard case .remembered(let remembered)? = rows.last(where: { if case .remembered = $0 { true } else { false } }),
                  let fact = remembered.facts.first?.fact
            else { throw Failure(description: "no Remembered row with a fact") }
            model.openMemory(fact)
        default:
            throw Failure(description: "nothing to open named \(name)")
        }
    }

    // MARK: Keys

    /// US-layout key codes by index, so handlers that read `keyCode` see the
    /// real one for these keys; any other character is sent with code 0.
    private static let keyCodes = Array("asdfhgzxcv\u{0}bqweryt123465=97-80]ou[ip\u{0}lj'k;\\,/nm.\u{0} `")
    private static let named: [String: (code: UInt16, character: Int)] = [
        "return": (KeyCode.return, 0x0D), "tab": (KeyCode.tab, 0x09), "space": (KeyCode.space, 0x20),
        "delete": (KeyCode.delete, 0x7F), "escape": (KeyCode.escape, 0x1B),
        "left": (KeyCode.left, NSLeftArrowFunctionKey), "right": (KeyCode.right, NSRightArrowFunctionKey),
        "down": (KeyCode.down, NSDownArrowFunctionKey), "up": (KeyCode.up, NSUpArrowFunctionKey),
    ]

    private func modifiers(_ names: [String]) throws -> NSEvent.ModifierFlags {
        try names.reduce(into: []) { flags, name in
            switch name.lowercased() {
            case "cmd", "command": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "opt", "option", "alt": flags.insert(.option)
            case "ctrl", "control": flags.insert(.control)
            default: throw Failure(description: "unknown modifier \(name)")
            }
        }
    }

    /// Keys go where they would with Peel in front: its key window, else a
    /// menu or panel it has open, else the main window, made key within Peel.
    private func post(_ key: String, modifiers: NSEvent.ModifierFlags) throws {
        let panel = keyPanel
        if NSApp.keyWindow == nil { (panel ?? main)?.makeKey() }
        guard let window = panel ?? NSApp.keyWindow ?? main else { throw Failure(description: "no window") }
        var modifiers = modifiers
        let characters: String
        let code: UInt16
        if let special = Self.named[key.lowercased()] {
            characters = String(Character(UnicodeScalar(UInt16(special.character))!))
            code = special.code
            if special.character >= 0xF700 { modifiers.formUnion([.function, .numericPad]) }
        } else if key.count == 1, let character = key.first {
            characters = key
            code = Self.keyCodes.firstIndex(of: Character(character.lowercased())).map(UInt16.init) ?? 0
            if character.isUppercase { modifiers.insert(.shift) }
        } else {
            throw Failure(description: "unknown key \(key)")
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: modifiers.contains(.shift) ? characters : characters.lowercased(),
                isARepeat: false, keyCode: code
            ) else { throw Failure(description: "cannot make key \(key)") }
            // Only a panel: an open menu takes its keys through Peel's key monitor.
            if let panel, NSApp.keyWindow !== panel, (model()?.mainPresenter as? MenuPresenter)?.isOpen != true {
                // Never active, Peel gets no key window, and a posted key goes
                // to the main window: the panel is handed its keys itself.
                panel.sendEvent(event)
                continue
            }
            if type == .keyDown { offerKeyEquivalents() }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// AppKit offers a key with ⌘ to the key window's views
    /// (`performKeyEquivalent`) before the menu bar and the view with the
    /// keyboard. Offscreen, Peel is never active, so no window is key and
    /// that pass never runs: a shortcut on a view (`.hiddenShortcut`, such
    /// as ⌘I) then reached only the focused view's `keyDown`, and a text
    /// field or the composer took it as nothing. So the driver offers it,
    /// as the key window would have, after Peel's own key monitors: they
    /// run in the order they started, so this one starts again for each key.
    private func offerKeyEquivalents() {
        if let keyEquivalents { NSEvent.removeMonitor(keyEquivalents) }
        keyEquivalents = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.contains(.command), let window = event.window else { return event }
            return MainActor.assumeIsolated { !window.isKeyWindow && window.performKeyEquivalent(with: event) } ? nil : event
        }
    }

    // MARK: List journeys

    /// Samples every list each frame (as near as a 120 Hz timer comes)
    /// until `seconds` have passed.
    private func startProbe(_ name: String, for seconds: Double) throws {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else {
            throw Failure(description: "a probe's name is a plain file name")
        }
        try finishProbe()
        let start = Date.now
        probe = Probe(name: name, start: start, end: start.addingTimeInterval(min(seconds, 60)))
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        probeTimer = timer
        probeActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "list probe")
        // Out of the background band `Offscreen.start` puts it in, whose
        // timers are coalesced too, for the probe's few seconds.
        setpriority(PRIO_DARWIN_PROCESS, 0, 0)
        sample()
    }

    private func sample() {
        guard let probe, let model = model() else { return }
        guard Date.now < probe.end else {
            do { try finishProbe() } catch { Offscreen.log("drive: probe \(probe.name) not written: \(error)") }
            return
        }
        let sample = Probe.Sample(
            t: Date.now.timeIntervalSince(probe.start), width: Double(main?.frame.width ?? 0), panelX: ListProbe.drawnPanel(in: main),
            lists: ListProbe.capture(),
            chatRows: model.chatRows, threadRows: model.threadRows, target: target
        )
        self.probe?.samples.append(sample)
    }

    private func finishProbe() throws {
        probeTimer?.invalidate()
        probeTimer = nil
        if let probeActivity {
            ProcessInfo.processInfo.endActivity(probeActivity)
            setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG)
        }
        probeActivity = nil
        guard let probe else { return }
        self.probe = nil
        struct Sample: Encodable {
            let t: Double
            let width: Double
            /// Where a side panel is drawn, if one is (`ListProbe.drawnPanel`).
            let panelX: Double?
            let lists: [ListProbe.List]
        }
        struct File: Encodable {
            let name: String
            let events: [Probe.Event]
            let samples: [Sample]
        }
        // Each list's rows by index, and each row's tag, made once.
        var indices: [[String]: [String: Int]] = [:]
        var tags: [String: String] = [:]
        func tag(_ id: String) -> String {
            if let tag = tags[id] { return tag }
            let tag = ListProbe.tag(id)
            tags[id] = tag
            return tag
        }
        let samples = probe.samples.map { sample in
            Sample(t: sample.t, width: sample.width, panelX: sample.panelX.map(Double.init), lists: sample.lists.map { capture in
                let rows = capture.kind == "chat" ? sample.chatRows : capture.kind == "thread" ? sample.threadRows : []
                let index = indices[capture.ids] ?? Dictionary(capture.ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                indices[capture.ids] = index
                let target = sample.target.flatMap { uuid in rows.first { $0.holds(uuid) }?.id }
                return ListProbe.list(capture, divider: rows.first(where: \.startsNew)?.id, target: target, index: index, tag: tag)
            })
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(File(name: probe.name, events: probe.events, samples: samples))
            .write(to: output.appendingPathComponent("\(probe.name).probe.json"))
        Offscreen.log("drive: probe \(probe.name), \(probe.samples.count) frames")
    }

    /// As a click on a row's "N replies" opens its thread: `newest`, the
    /// newest row with one (else the newest message); `visible`, the newest in view with one, else
    /// the top message in view (the thread it would start); or a row's index.
    private func openThread(_ which: String) throws {
        guard let model = model() else { throw Failure(description: "no account open") }
        if which == "from-threads" {
            // As a card in the Threads list: at its first new reply, if any.
            guard let summary = model.threads.first else { throw Failure(description: "no threads") }
            ThreadPanel.opening { model.openThread(summary) }
            return Offscreen.log("drive: thread from Threads in \(summary.chat.prefix(12))")
        }
        guard case .chat = model.destination else { throw Failure(description: "no chat open") }
        let rows = model.chatRows.enumerated().filter { $0.element.kind == .message }
        let row: ChatRow?
        switch which {
        case "newest":
            // A direct message's threads are not folded: its newest message.
            row = (rows.last { $0.element.summary != nil } ?? rows.last)?.element
        case "visible":
            let inView = Set(ListProbe.inView(kind: "chat"))
            let shown = rows.filter { inView.contains($0.element.id) }
            row = (shown.last { $0.element.summary != nil } ?? shown.first)?.element
        case "visible2":
            let inView = Set(ListProbe.inView(kind: "chat"))
            row = rows.filter { inView.contains($0.element.id) }.dropFirst().first?.element
        default:
            guard let index = Int(which) else { throw Failure(description: "no thread \(which)") }
            row = rows.first { $0.offset == index }?.element
        }
        guard let row else { throw Failure(description: "no row for thread \(which)") }
        ThreadPanel.opening {
            if let summary = row.summary {
                model.openThread(ThreadRef(chat: summary.chat, uuid: summary.uuid))
            } else {
                model.openThread(of: row.message)
            }
        }
        Offscreen.log("drive: thread on row \(model.chatRows.firstIndex { $0.id == row.id } ?? -1)")
    }

    /// Up (positive) or down by `points`, as a live scroll by hand: the
    /// list's own scroll view says a live scroll started, moves a step a
    /// frame and says it ended, as it does for a trackpad. (Wheel events
    /// cannot be aimed at a window off the screens: their place is held to
    /// the displays.)
    private func scroll(by points: Double, in kind: String, steps: Int? = nil) async throws {
        let view = try scrollView(kind)
        let steps = max(1, steps ?? Int((abs(points) / 40).rounded(.up)))
        let delta = points / Double(steps)
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: view)
        for _ in 0..<steps {
            move(view, by: delta)
            center.post(name: NSScrollView.didLiveScrollNotification, object: view)
            try await Task.sleep(for: .milliseconds(16))
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: view)
    }

    /// One tick of a mouse wheel: the clip moved once, with no live scroll
    /// around it, as AppKit moves it for a wheel that is not a trackpad.
    private func wheel(by points: Double, in kind: String) throws {
        move(try scrollView(kind), by: points)
        Offscreen.log("drive: wheel \(Int(points)) pt in the \(kind) list")
    }

    /// The list's clip `points` up (negative, down), within its content.
    private func move(_ view: NSScrollView, by points: Double) {
        let clip = view.contentView
        let range = max((view.documentView?.frame.height ?? 0) - clip.bounds.height, 0)
        // Up is towards the document's top.
        let y = min(max(clip.bounds.origin.y + (clip.isFlipped ? -points : points), 0), range)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        view.reflectScrolledClipView(clip)
    }

    // MARK: The agent chat

    private func agent(_ what: String, _ step: Step) async throws {
        guard let model = model() else { throw Failure(description: "no account open") }
        if what == "seed" {
            model.agent = try OffscreenAgent.session(turns: step.turns ?? 12)
            return Offscreen.log("drive: agent seeded, \(model.agent?.turns.count ?? 0) turns")
        }
        guard let agent = model.agent else { throw Failure(description: "no agent") }
        switch what {
        case "connect":
            // The Connect panel's Connect with a key no provider takes (its
            // field is secure, which posted keys never reach): kept, and handed to strut.
            try agent.connect(AgentCredential(provider: .anthropic, model: AgentProvider.anthropic.recommendedModel,
                                              apiKey: "offscreen-placeholder"))
            model.agentConnectFrom = nil
            Offscreen.log("drive: agent connected with a placeholder key")
        case "remove":
            // Account › Peel agent's Remove, confirmed.
            try agent.removeKey()
            Offscreen.log("drive: agent key removed")
        case "expand":
            // As a click on the chevron: the list told first, then opened.
            guard let engine = ListProbe.geometry(kind: "agent") as? MessageTableEngine<AgentListRow> else {
                throw Failure(description: "no agent list")
            }
            let inView = Set(ListProbe.inView(kind: "agent"))
            guard let row = engine.rows.last(where: { row in
                guard inView.contains(row.id), case .turn(let turn, _) = row.kind else { return false }
                return !turn.tools.isEmpty
            }) else { throw Failure(description: "no tool row in view") }
            let disclosure = AgentDisclosures(rowID: row.id, rows: model.agentOpenRows).open("tool0")
            disclosure.toggle(expanding: engine.expanding)
            Offscreen.log("drive: agent tool row \(engine.rows.firstIndex { $0.id == row.id } ?? -1) "
                + (disclosure.isOpen ? "opened" : "closed"))
        case "memory":
            guard let server = MemoryServer(base: URL(string: "http://127.0.0.1:9")!, key: "offscreen") else {
                throw Failure(description: "no stub memory server")
            }
            if model.memoryServer == nil { model.memoryServer = server }
            model.openMemory(MemoryRef(id: "offscreen", name: "A remembered fact"))
            Offscreen.log("drive: memory open beside the agent chat")
        case "memory-close":
            // As the memory's X does.
            model.closeMemory()
        default:
            throw Failure(description: "no agent step \(what)")
        }
    }

    // MARK: Proposals

    /// `{"proposal": "tribe-accept"}` (or `tribe-reject`) answers the first
    /// waiting proposal card under a post in the open tribe, as the click of
    /// the one who decides it does (a box's is decided on the box).
    /// `"tribe-open"` opens every card under a post in the open tribe, as a
    /// click on each title does.
    /// Debug builds only.
    private func proposal(_ what: String) async throws {
        #if DEBUG
        guard let model = model() else { throw Failure(description: "no account open") }
        switch what {
        case "tribe-open":
            // As a click on the title of every card under a post in the open tribe.
            for row in model.chatRows {
                for record in row.strutProposals?.proposed ?? [] {
                    AgentDisclosures(rowID: row.id, rows: model.agentOpenRows).open("card-\(record.id)").set(true)
                }
            }
        case "tribe-accept", "tribe-reject":
            // As a click on the first waiting card under a post in the open tribe.
            let waiting = model.proposals.kept.values
                .filter { $0.post?.tribe == model.selectedChat && !$0.isOver && $0.record.status == .pending && $0.answeredAt == nil }
                .sorted { ($0.readAt, $0.record.id) < ($1.readAt, $1.record.id) }
            guard let card = waiting.first else { throw Failure(description: "no proposal waiting on a post in the open tribe") }
            await model.proposals.answerInTribe(card.key, accept: what == "tribe-accept")
            let after = model.proposals.kept[card.key]
            Offscreen.log("drive: \(what) \(card.record.id): answered \(after?.answer.map { $0 ? "accept" : "reject" } ?? "not")"
                + (model.proposals.notes[card.key].map { " · \($0)" } ?? ""))
        default:
            throw Failure(description: "no proposal step \(what)")
        }
        #else
        throw Failure(description: "the proposal steps run in a debug build only")
        #endif
    }

    /// Past the list's end (down, negative) or its top by `points` over
    /// `seconds`, a frame at a time, as a live scroll whose position runs
    /// out of the content's range; then, the gesture ended, back to that
    /// end over `back` seconds, easing out, as AppKit's rubber band returns.
    private func overscroll(by points: Double, in kind: String, over seconds: Double, back: Double) async throws {
        let view = try scrollView(kind)
        guard let clip = view.contentView as? ListClipView else { throw Failure(description: "the \(kind) list has no rubber band") }
        let center = NotificationCenter.default
        let range = max((view.documentView?.frame.height ?? 0) - clip.bounds.height, 0)
        // Up is towards the document's top.
        let dy = clip.isFlipped ? -points : points
        let edge = dy < 0 ? 0 : range
        let start = clip.bounds.origin.y
        let far = edge + dy
        func set(_ y: Double) {
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: y))
            view.reflectScrolledClipView(clip)
        }
        // AppKit lets the clip past the content only for a trackpad's
        // gesture, which cannot be made off the screens: its stand-in.
        clip.elastic = true
        defer { clip.elastic = false }
        let push = max(1, Int((seconds * 60).rounded()))
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: view)
        for step in 1...push {
            set(start + (far - start) * Double(step) / Double(push))
            center.post(name: NSScrollView.didLiveScrollNotification, object: view)
            try await Task.sleep(for: .milliseconds(16))
        }
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: view)
        let frames = max(1, Int((back * 60).rounded()))
        for step in 1...frames {
            let t = Double(step) / Double(frames)
            set(far + (edge - far) * (1 - pow(1 - t, 3)))
            try await Task.sleep(for: .milliseconds(16))
        }
        Offscreen.log("drive: overscroll \(Int(points)) pt, back at \(Int(clip.bounds.origin.y)) of \(Int(range))")
    }

    /// The pointer moved onto the middle of the `index`th row in view,
    /// from the top (negative from the bottom), whole or in part, as the
    /// list's tracking area reports a mouse moved there. A window off the
    /// screens gets no tracking events of its own.
    private func hover(row index: Int, in kind: String) throws {
        let view = try scrollView(kind)
        guard let window = view.window, let table = view.documentView else { throw Failure(description: "no \(kind) list") }
        let clip = view.contentView
        let visible = clip.convert(clip.bounds, to: nil)
        let rows = table.subviews.compactMap { $0 as? NSTableRowView }
            .filter { $0.view(atColumn: 0) is HostCell }
            .map { $0.convert($0.bounds, to: nil) }
            .filter { $0.intersects(visible) && $0.height > 0 }
            .sorted { $0.maxY > $1.maxY }
        let at = index < 0 ? rows.count + index : index
        guard rows.indices.contains(at) else { throw Failure(description: "no row \(index) in view of \(rows.count)") }
        let frame = rows[at].intersection(visible)
        guard let event = NSEvent.mouseEvent(
            with: .mouseMoved, location: NSPoint(x: frame.midX, y: frame.midY), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 0, pressure: 0
        ) else { throw Failure(description: "no mouse event") }
        view.mouseMoved(with: event)
        Offscreen.log("drive: hover row \(index) of \(rows.count) in view, \(Int(visible.maxY - rows[at].maxY)) pt below the top")
    }

    /// Scrolls until row `index` is laid out, then puts its top at the list's top.
    private func scroll(toRow index: Int, in kind: String) async throws {
        for _ in 0..<40 {
            guard let end = ListProbe.geometry(kind: kind), end.ids.indices.contains(index) else {
                throw Failure(description: "no row \(index) in the \(kind) list")
            }
            let height = end.view.upperBound - end.view.lowerBound
            if let frame = end.frames[end.ids[index]] {
                let distance = Double(end.view.lowerBound - frame.minY)
                if abs(distance) > 0.5 { try await scroll(by: distance, in: kind) }
                return
            }
            let laid = end.ids.indices.filter { end.frames[end.ids[$0]] != nil }
            let up = laid.min().map { index < $0 } ?? true
            try await scroll(by: Double(height) * 0.8 * (up ? 1 : -1), in: kind)
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(description: "row \(index) never laid out")
    }

    /// The scroll view showing the list, found by what the list last
    /// reported: its content's height, its own height and its offset.
    private func scrollView(_ kind: String) throws -> NSScrollView {
        guard let end = ListProbe.geometry(kind: kind), let root = main?.contentView else {
            throw Failure(description: "no \(kind) list")
        }
        if let view = end.scrollView { return view }
        var found: [NSScrollView] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(root)
        // The one whose content, height and place in it are all the list's;
        // two lists matching on all three would be refused, not guessed.
        let height = end.view.upperBound - end.view.lowerBound
        let matches = found.filter { scroll in
            abs((scroll.documentView?.frame.height ?? 0) - end.content) < 1
                && abs(scroll.contentView.bounds.height - height) < 1
                && abs(scroll.contentView.bounds.minY - end.view.lowerBound) < 1
        }
        guard matches.count == 1, let view = matches.first else {
            throw Failure(description: "\(matches.count) scroll views match the \(kind) list among \(found.count)")
        }
        return view
    }

    /// The window's width, in steps a frame apart over `seconds`, as a drag.
    private func resize(to width: Double, over seconds: Double) async throws {
        guard let window = main else { throw Failure(description: "no window") }
        let start = Double(window.frame.width)
        let steps = max(1, Int(seconds * 60))
        for step in 1...steps {
            var frame = window.frame
            frame.size.width = start + (width - start) * Double(step) / Double(steps)
            window.setFrame(frame, display: true)
            if step < steps { try await Task.sleep(for: .milliseconds(16)) }
        }
        Offscreen.log("drive: window \(Int(window.frame.width)) wide")
    }

    /// A jump step: the `back`th newest message, or the one under the
    /// newest image older than the newest `older`.
    private struct JumpTarget: Decodable {
        var back: Int?
        var older: Int?
        var below: String?

        private enum CodingKeys: String, CodingKey { case older, below }

        init(from decoder: Decoder) throws {
            if let back = try? decoder.singleValueContainer().decode(Int.self) {
                self.back = back
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            older = try container.decodeIfPresent(Int.self, forKey: .older)
            below = try container.decodeIfPresent(String.self, forKey: .below)
        }
    }

    /// To a message of the open chat, as a search match or a notification
    /// goes (`focus(on:)`).
    private func jump(_ to: JumpTarget) async throws {
        guard let model = model(), case .chat(let chat) = model.destination, let storage = model.engine?.storage else {
            throw Failure(description: "no chat open")
        }
        var messages: [Message] = []
        for try await timeline in storage.timeline(in: chat, limit: to.back.map { max(Storage.pageSize, $0) } ?? 1_000) {
            messages = timeline.messages
            break
        }
        let message: Message
        if let back = to.back {
            guard back >= 1, messages.count >= back else { throw Failure(description: "fewer than \(back) messages") }
            message = messages[messages.count - back]
        } else {
            guard to.below == "image" else { throw Failure(description: "a jump below \(to.below ?? "nothing")") }
            let older = messages.dropLast(to.older ?? 0)
            guard let index = older.indices.last(where: { older[$0].attachmentKind == .image && $0 + 1 < older.endIndex }) else {
                throw Failure(description: "no image older than the newest \(to.older ?? 0)")
            }
            message = messages[index + 1]
            Offscreen.log("drive: to the message under image \(index) of \(messages.count)")
        }
        target = message.uuid
        model.focus(on: message)
    }

    // MARK: Snapshots

    /// The main window as `name.png`, any other window Peel shows (a menu,
    /// a panel) as `name-1.png` and on, front to back. At the screen's
    /// scale: on a Retina Mac a point is two pixels.
    private func snapshot(_ name: String) async throws {
        guard !name.isEmpty, !name.contains("/"), !name.hasPrefix(".") else {
            throw Failure(description: "a snapshot's name is a plain file name")
        }
        // `NSApp.windows`, not `orderedWindows`, which leaves out panels (`FloatingWindow`).
        let windows = NSApp.windows.filter(\.isVisible).sorted { $0.canBecomeMain && !$1.canBecomeMain }
        for (index, window) in windows.enumerated() {
            guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else { continue }
            try png.write(to: output.appendingPathComponent(index == 0 ? "\(name).png" : "\(name)-\(index).png"))
            // A web page draws in another process and is blank above: a picture of its own.
            for (page, web) in webViews(in: view).enumerated() {
                let configuration = WKSnapshotConfiguration()
                configuration.afterScreenUpdates = false
                guard let image = try? await web.takeSnapshot(configuration: configuration), let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { continue }
                try png.write(to: output.appendingPathComponent("\(name)-page\(page == 0 ? "" : "-\(page)").png"))
            }
        }
    }

    private func webViews(in view: NSView) -> [WKWebView] {
        (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(webViews)
    }

    private func until(_ what: String, timeout: Double, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(timeout)
        while !condition() {
            guard Date.now < deadline else { throw Failure(description: "timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}

extension TalkStore {
    /// The Talk call for a drive's log: its home and where it stands, never its ticket.
    fileprivate var note: String {
        guard let home else { return "none" }
        return switch state {
        case .starting: "\(home.id) starting"
        case .failed(let words): "\(home.id) failed: \(words)"
        case .on(let media): "\(home.id) on: \((media as? TalkSession)?.phase.words ?? "joined")"
        }
    }
}
#endif
