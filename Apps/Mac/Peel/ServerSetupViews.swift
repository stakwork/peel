import PeelAgent
import PeelCore
import PeelUI
import SwiftUI

/// Setting up a server of the person's own (docs/server-setup.md): what the
/// app's file says of itself and where the server is, then the line to paste
/// there and the code it ends with, then what to approve.
struct ServerSetUpForm: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""
    @State private var problem: String?

    var body: some View {
        let adding = model.addingApp
        VStack(alignment: .leading, spacing: 14) {
            if let app = adding.app, let file = adding.sets {
                FormLabel(String(localized: "Set up a server for \(app.name)"))
                AppFacts(app: app, downloads: file.address).font(Theme.font(13))
                Text("It installs a program on your server and an app on this Mac. Go on only if you trust who gave it to you.")
                    .font(Theme.font(13))
                    .fixedSize(horizontal: false, vertical: true)
                FormItem(label: "Your server's address", problem: problem) {
                    FormTextField(label: String(localized: "Your server's address"), prompt: "example.com", text: $address, problem: problem != nil, focusOnAppear: true)
                        .onSubmit(start)
                }
            } else if adding.working {
                Text("Reading…").muted()
            }
            FormFooter(problem: adding.problem) {
                Button("Cancel", action: adding.close).buttonStyle(.peel(.outline)).disabled(adding.working)
                if adding.sets != nil {
                    Button("Continue", action: start)
                        .buttonStyle(.peel(.primary))
                        .keyboardShortcut(.defaultAction)
                        .disabled(address.trimmed.isEmpty)
                }
            }
        }
        .padding(settingsRowPadding)
        .onChange(of: address) { problem = nil }
    }

    private func start() { problem = model.startServer(at: address) }
}

/// The line and the code (`ServerSetup.Stage.line`).
struct ServerLineForm: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    let owner: ServerOwner
    let setup: ServerSetup
    @State private var code = ""
    @State private var problem: String?
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormLabel(String(localized: "Set up \(setup.place)"), detail: String(localized: "Open UDP port \(port) on your server to everyone."))
            FormItem(label: "1. Paste this line on your server") {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text(verbatim: setup.line ?? "")
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(4)
                        .truncationMode(.middle)
                    if let line = setup.line { CopyButton(String(localized: "Copy line"), text: line).buttonStyle(.peel(.outline)) }
                }
            }
            FormItem(label: "2. Paste the code it gives you", problem: problem) {
                FormTextField(label: String(localized: "Code"), prompt: "srun1_…", text: $code, problem: problem != nil, secure: true)
                    .onSubmit(take)
            }
            if naming { ServerNameField(name: $name, submit: take) }
            FormFooter(problem: nil) {
                ServerCancelButton(server: server, setup: setup)
                Button("Continue", action: take)
                    .buttonStyle(.peel(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(code.trimmed.isEmpty || (naming && name.trimmed.isEmpty))
            }
        }
        .padding(settingsRowPadding)
        .onChange(of: code) { (problem, naming) = (nil, false) }
    }

    private var port: String { ServerPlace(setup.place).map { String($0.port) } ?? "" }

    private func take() {
        (problem, naming) = model.takeServerCode(code, name: naming ? name : nil, for: server).asked
    }
}

/// What the server will do, to approve with Touch ID; until it answered, what
/// Peel waits for (`ServerSetup.Stage.approve`).
struct ServerApproveForm: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    let owner: ServerOwner
    let setup: ServerSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormLabel(String(localized: "Approve \(setup.place)"))
            if let review = owner.review {
                FactList(labelWidth: 110) {
                    ServerTextFact(String(localized: "It can"), review.can.joined(separator: "\n"))
                    let will = review.actions.filter { !$0.asksFirst }.flatMap(\.does), asks = review.actions.filter(\.asksFirst).flatMap(\.does)
                    if !will.isEmpty { ServerTextFact(String(localized: "It will"), will.joined(separator: "\n")) }
                    if !asks.isEmpty { ServerTextFact(String(localized: "Asks you first"), asks.joined(separator: "\n")) }
                    if !review.left.isEmpty {
                        // Its own day each: more than one update may have left something out.
                        ServerTextFact(String(localized: "Still allowed"), review.left.flatMap { left in
                            left.does.map { String(localized: "\($0), until \(left.until.formatted(date: .abbreviated, time: .omitted))") }
                        }.joined(separator: "\n"))
                    }
                    if !review.people.isEmpty { ServerTextFact(String(localized: "People"), review.people.joined(separator: "\n")) }
                    ServerTextFact(String(localized: "Until"), review.until.formatted(date: .abbreviated, time: .omitted))
                    // Whatever its maker's words above say, this is all it can use.
                    Fact(String(localized: "In detail")) {
                        if server.showingDetails {
                            Text(verbatim: review.bounds.joined(separator: "\n\n")).muted().fixedSize(horizontal: false, vertical: true)
                        }
                    } trailing: {
                        Button(server.showingDetails ? String(localized: "Hide details") : String(localized: "Show details")) {
                            server.showingDetails.toggle()
                        }
                        .buttonStyle(.peel(.outline))
                    }
                }
            } else if owner.problem == nil {
                HStack(spacing: Theme.Space.sm) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for your server…").muted()
                }
            }
            if let problem = owner.problem ?? refused { ServerProblemLine(problem) }
            FormFooter(problem: nil) {
                ServerCancelButton(server: server, setup: setup)
                if owner.review == nil {
                    Button("Show the line") { model.showServerLine(server) }.buttonStyle(.peel(.outline))
                }
                Button { Task { await model.asServerOwner(server) { await $0.approve() } } } label: {
                    Text("Approve").buttonProgress(owner.working && owner.review != nil)
                }
                .buttonStyle(.peel(.primary))
                .disabled(owner.review == nil || owner.working)
            }
        }
        .padding(settingsRowPadding)
    }

    private var refused: String? { server.status == .refused ? ServerProblem.refused.description : nil }
}

/// Leaves the setup: an update alone, or all of it when nothing was approved yet.
private struct ServerCancelButton: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    let setup: ServerSetup
    @State private var removing = false

    var body: some View {
        Group {
            if setup.ends != nil, !setup.canCancel {
                // A new code after an approval: there is no going back to the old one.
                InlineConfirm(trigger: String(localized: "Remove"), prompt: String(localized: "Remove \(setup.place)?"),
                              explanation: ServerWords.removing(setup, listed: false),
                              confirm: String(localized: "Remove"), alignment: .trailing, confirming: $removing) { await model.removeServer(server) }
            } else {
                Button("Cancel") {
                    if setup.ends == nil { Task { await model.removeServer(server) } } else { model.leaveServerUpdate(server) }
                }
                .buttonStyle(.peel(.outline))
            }
        }
        .disabled(server.owner?.working == true)
    }
}

/// Rows under a server set up from here: until when it is approved with
/// Renew, and the people let in.
struct ServerOwnerRows: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    let owner: ServerOwner
    let setup: ServerSetup

    var body: some View {
        let adding = server.addingPerson
        if let ends = setup.ends {
            Fact(String(localized: "Approved")) {
                VStack(alignment: .leading, spacing: 2) {
                    if setup.needsRenewal() {
                        Text(verbatim: ServerWords.ends(ends)).foregroundStyle(Theme.attention)
                    } else {
                        Text("Until \(ends.formatted(date: .abbreviated, time: .omitted))").muted()
                    }
                    if let problem = owner.problem, !adding { ServerProblemLine(problem) }
                }
            } trailing: {
                if setup.stage == .send {
                    Button { Task { await model.asServerOwner(server) { await $0.send() } } } label: { Text("Try again").buttonProgress(owner.working) }
                        .buttonStyle(.peel(.outline))
                        .disabled(owner.working)
                } else if setup.needsRenewal() {
                    Button { Task { await model.asServerOwner(server) { await $0.renew() } } } label: { Text("Renew").buttonProgress(owner.working && !adding) }
                        .buttonStyle(.peel(.primary))
                        .disabled(owner.working || server.status != .connected)
                }
            }
        }
        ForEach(setup.people) { ServerPersonRow(server: server, owner: owner, person: $0) }
        ForEach(setup.notOutYet) { ServerLeavingRow(leaving: $0, outBy: setup.outBy()) }
        if adding {
            AddServerPersonForm(server: server, owner: owner) {
                server.addingPerson = false
                owner.clearProblem()
            }
        } else {
            Fact(String(localized: "People")) {
                Text("They use this server from their own Peel.").muted()
            } trailing: {
                Button("Add a person") {
                    owner.clearProblem()
                    server.addingPerson = true
                }
                .buttonStyle(.peel(.outline))
                .disabled(owner.working || setup.stage != .done || server.status != .connected)
            }
        }
    }
}

private struct ServerPersonRow: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    let owner: ServerOwner
    let person: ServerPerson
    @State private var removing = false

    var body: some View {
        Fact(person.name) {
            Text(verbatim: person.key).muted().lineLimit(1).truncationMode(.middle)
        } trailing: {
            HStack(spacing: Theme.Space.sm) {
                if !removing {
                    CopyButton(String(localized: "Copy their code")) { owner.code(for: person).map { Clipboard.copy($0) } ?? false }
                        .buttonStyle(.peel(.outline))
                }
                InlineConfirm(trigger: String(localized: "Remove"), prompt: String(localized: "Remove \(person.name)?"),
                              confirm: String(localized: "Remove"), alignment: .trailing, confirming: $removing) {
                    _ = await model.asServerOwner(server) { await $0.remove(person) }
                }
                .disabled(owner.working || server.status != .connected)
            }
        }
    }
}

/// Someone taken off the list who may still get in, until the server says
/// it has the new one; after a while, how to do it there.
private struct ServerLeavingRow: View {
    let leaving: ServerSetup.Leaving
    let outBy: Date
    @State private var late = false

    var body: some View {
        Fact(leaving.name) {
            VStack(alignment: .leading, spacing: 4) {
                if late {
                    Text("Not removed yet. Run this on your server:").foregroundStyle(Theme.attention)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: leaving.command)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Not removed yet. Waiting for your server.").foregroundStyle(Theme.attention)
                }
            }
        } trailing: {
            if late { CopyButton(String(localized: "Copy"), text: leaving.command).buttonStyle(.peel(.outline)) }
        }
        .task(id: outBy) {
            late = outBy <= .now
            guard !late, (try? await Task.sleep(for: .seconds(outBy.timeIntervalSinceNow))) != nil else { return }
            late = true
        }
    }
}

private struct AddServerPersonForm: View {
    @Environment(AppModel.self) private var model
    let server: ServerState
    let owner: ServerOwner
    let done: () -> Void
    @State private var key = ""
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            FormLabel(String(localized: "Add a person"), detail: String(localized: "In their Peel: Account, Connections, Connect private server, Copy public key. They send it to you."))
            FormItem(label: "Their key") {
                FormTextField(label: String(localized: "Their key"), prompt: String(localized: "Paste it here"), text: $key, monospaced: true, focusOnAppear: true)
            }
            FormItem(label: "Name") {
                FormTextField(label: String(localized: "Name"), text: $name).onSubmit(add)
            }
            if let problem = owner.problem { ServerProblemLine(problem) }
            FormFooter(problem: nil) {
                Button("Cancel", action: done).buttonStyle(.peel(.outline)).disabled(owner.working)
                Button(action: add) { Text("Add").buttonProgress(owner.working) }
                    .buttonStyle(.peel(.primary))
                    .disabled(owner.working || key.trimmed.isEmpty || name.trimmed.isEmpty)
            }
        }
        .padding(settingsRowPadding)
    }

    private func add() {
        Task { if await model.asServerOwner(server, { await $0.add(person: key, name: name) }) { done() } }
    }
}

struct ServerProblemLine: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text)
            .font(Theme.font(12))
            .foregroundStyle(Theme.attention)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Words from an app's file or the server, whole.
private struct ServerTextFact: View {
    let label: String
    let text: String
    init(_ label: String, _ text: String) { (self.label, self.text) = (label, text) }

    var body: some View {
        Fact(label) {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } trailing: { EmptyView() }
    }
}
