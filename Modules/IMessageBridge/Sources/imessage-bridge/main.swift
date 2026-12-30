import Foundation
import IMessageBridgeKit
import PeelCore

// The iMessage bridge: its own Sphinx account, a contact in Peel, relaying
// to and from the Messages app on this Mac (README.md). Like the `peel`
// command it keeps the account's words in a plain, owner-only file under a
// development profile; it is the bridge's own account, never the person's.

let usage = """
    usage: imessage-bridge [--profile <name>] <command>

      signup <invite|->   make the bridge's account from an invite made in Peel ("-" reads it from stdin)
      status              the paired account, the contacts the bridge knows, the last row read
      pair <pubkey>       let this Sphinx account (and only it) send through the bridge
      unpair              remove the pairing
      run                 relay until stopped (--poll <seconds>, default 3; --allow-group-replies; --insecure)
    """

struct SphinxAdapter: SphinxSender {
    let engine: Engine
    func send(_ text: String, to pubkey: String, inThread: String?, metadata: String?) async throws -> String? {
        try await engine.sendText(text, to: pubkey, inThread: inThread, metadata: metadata)
    }
}

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data("error: \(text)\n".utf8))
    exit(1)
}

setvbuf(stdout, nil, _IOLBF, 0)
umask(0o077)
struct Args {
    var items: [String]
    mutating func option(_ name: String) -> String? {
        guard let i = items.firstIndex(of: name), i + 1 < items.count else { return nil }
        defer { items.removeSubrange(i...i + 1) }
        return items[i + 1]
    }
    mutating func flag(_ name: String) -> Bool {
        guard let i = items.firstIndex(of: name) else { return false }
        items.remove(at: i)
        return true
    }
}
var args = Args(items: Array(CommandLine.arguments.dropFirst()))

do {
    let profile = try Profile(name: args.option("--profile") ?? "imessage-bridge", kind: .development)
    let store = StateStore(url: profile.directory.appending(path: "imessage/state.json"))
    let insecure = args.flag("--insecure")
    let poll = args.option("--poll").flatMap(Double.init) ?? 3
    let allowGroups = args.flag("--allow-group-replies")
    guard !args.items.isEmpty else { print(usage); exit(0) }
    let command = args.items.removeFirst()
    switch command {
    case "signup":
        guard let text = args.items.first else { fail("signup needs an invite, or - for stdin") }
        let invite = try Engine.parseInvite(text == "-" ? readLine() ?? "" : text)
        _ = try await Account.signup(profile, invite: invite, alias: "iMessage", pin: "", allowUntrustedCertificate: insecure)
        print("account created; next: imessage-bridge status, then pair <pubkey>")

    case "status":
        let state = try store.load()
        print("paired: \(state.allow.recipient ?? "no one")")
        print("last row read: \(state.cursor.lastRowID.map(String.init) ?? "not started")")
        let contacts = try Engine.contacts(in: Storage(directory: profile.directory, readOnly: true))
        print("contacts (pair one of these):")
        for contact in contacts { print("  \(contact.pubkey)") }

    case "pair":
        guard let key = args.items.first else { fail("pair needs a pubkey") }
        var state = try store.load()
        state.allow.pair(key)
        try store.save(state)
        print("paired")

    case "unpair":
        var state = try store.load()
        state.allow.unpair()
        try store.save(state)

    case "run":
        let state = try store.load()
        guard state.allow.recipient != nil else { fail("pair an account first") }
        let engine = try await Account.load(profile)
        var options = Bridge.Options()
        options.allowGroupReplies = allowGroups
        let bridge = Bridge(
            state: state, source: try ChatDatabase(), sphinx: SphinxAdapter(engine: engine), messenger: OsascriptMessenger(),
            options: options, persist: { try store.save($0) }, log: { print($0) })
        await engine.start(allowUntrustedCertificate: insecure)
        let events = Task {
            for await event in engine.events {
                guard case .message(let message, let arrival) = event, message.type == MessageType.text else { continue }
                // Only live replies are sent on: history and restores must not
                // send an old reply again.
                guard message.fromMe || arrival == .live else { continue }
                await bridge.handle(SphinxInbound(
                    chat: message.chat, fromMe: message.fromMe, tag: message.tag, uuid: message.uuid,
                    threadUUID: message.threadUUID, replyUUID: message.replyUUID, content: message.content))
            }
        }
        while !Task.isCancelled {
            do { try await bridge.pollOnce() } catch { print("poll failed: \(PeelError.readable(error))") }
            try await Task.sleep(for: .seconds(poll))
        }
        events.cancel()

    default:
        fail("unknown command \(command)\n\(usage)")
    }
} catch {
    fail(PeelError.readable(error))
}
