import Foundation
import PeelCore

/// What Jamie knows about connecting a server of the person's own: one
/// Concept page, shipped inside Peel as a strut package of that page alone
/// (docs/server-setup.md, "Jamie's page"). Its words are Peel's screens and
/// buttons by their names, so it changes with them. It names no kind of
/// server: each comes with a page of its own.
enum ServerPage {
    static let title = "Your Own Server"
    static let package = "peel/your-own-server"
    /// Only read by people: strut goes by the digest.
    static let version = "1.3.0"

    static let zip = PackageZip.make([
        "strut.yaml": Data("package: \(package)\nversion: \(version)\ndescription: How a person connects a server of their own to Peel.\n".utf8),
        "concepts/\(title).md": Data(page.utf8),
    ])

    /// The orchestrator's line about it.
    static let prompt = """
        For anything about the user's own server (setting one up, connecting to it, letting someone else use it, renewing it, \
        a server that does not answer), first read the Concept page "\(title)" and go by it, not by what you remember. \(asking)
        """

    /// The orchestrator's and a job's: a job doesn't read the orchestrator's lines.
    static let asking = """
        When the question is what happened or failed on the user's own server, or how something there stands, search for the page on its \
        kind of server, and ask the server itself with server/questions and server/ask before you answer. Its app and that app's steps show \
        only part of it, so finding nothing there is no answer. Say what the server's answers don't show. To change something there, \
        use server/do, also where that page has you give the user a link to approve: Peel asks them itself. They may have several \
        servers: say which one you asked, and when you can't tell which they mean, ask them.
        """

    static let page = """
        ---
        description: "How a person connects a server of their own to Peel, what they approve, and what to do when it doesn't answer. Open it first for anything about their own server: set up, connect, a code, a line to paste, let someone in, renew."
        parent: Orchestrator
        ---
        A person can connect a server they run themselves. An app they add to Peel
        then shows what is on it. Peel on their Mac keeps a private connection to the
        server, and can ask it only for what the person approved with Touch ID.

        They can have several, each with its own app and its own approval. What they approve
        for one counts on that one alone. Account, Connections, Private server lists them all,
        and its last row adds another. If two go by one name, Peel asks what to call the second
        on this Mac. An app works with one server at a time: **Use here** beside another
        server moves it there, and it stops working with the one before.

        Each kind of server comes with its own app, and most apps bring a page of their
        own: search for "<kind> Server" and read it too. Before that app is added there is
        no page, so finding none says nothing about whether the kind works. Then tell them
        how setting up goes, below, and that they need the app's file for that kind, from
        whoever makes it. Say you don't know of one unless you do.

        If they have no such app, only recommend: ask its maker, or what the server's own
        software offers. Never offer to build the app's file, or the program that runs on the
        server. An app you write that shows more is only for a server already connected.

        When they ask how to connect one, answer with the place in Peel, what they will do,
        in a few steps, and what Peel can then see and do there: only what the approve screen
        says. It asks for no password and no key.

        If they ask whether it is safe: the line installs its maker's program on their server,
        before the approve screen. What that program could do there, the approve screen doesn't
        limit. They should go on only if they trust who gave them the app's file.

        ## Set one up

        It is on the Mac: Account, Connections, Private server. You can open that screen
        for them with this link, which only opens it: [Private server](\(ServerScreenLink.text)).
        Setting up can't be done on the iPhone.

        They need the app's file (a .zip from whoever makes it) and a Linux server with
        Docker and an address of its own. One at home needs its UDP port forwarded by the
        router.

        1. **Set up a server**, and choose the app's file. Peel shows who the file says
           made it, its fingerprint and where the server's program is downloaded from.
           Peel can't check the maker: they should compare the fingerprint with one they
           got some other way.
        2. Type the server's address, then **Continue**. Peel shows one line.
        3. Open the UDP port Peel names, 51820 unless they typed another, to everyone.
           This is done where they rent the server, often under "firewall" or "security
           group", and in the server's own firewall if it has one.
        4. **Copy line**, and paste it on the server. It ends with a code that starts with
           `srun1_`. If it stops on the way, they can paste the same line again, as often
           as they like.
        5. Paste the code in Peel, then **Continue**.
        6. Peel shows what the server can do, what it will do by itself, what it asks them
           about first each time, and until when. In brackets is the step's own name: the words
           before it are the app maker's.
           **Approve** asks for Touch ID. Then the app is added, and **Open** shows it.

        Quitting Peel midway is fine: the same screen goes on where they were.

        ## What goes wrong

        | They see | Do |
        | --- | --- |
        | "No answer. Check two things…" | The port isn't open to everyone, or the address isn't this server's. Peel can't tell which. UDP, not TCP. Peel keeps trying by itself |
        | "This code is for …, not for the address you typed." | The code is from another server or an older line. **Cancel** and set it up again with the right address |
        | "Your server isn't ready yet." | Wait a minute. If it stays, look at what the line printed on the server |
        | "This server was set up for someone else." | **Show the line**, and paste it on the server again |
        | "The server asks for something else than its app says." | They shouldn't approve. The file and the server don't match: get the app's file again from its maker, or ask them |
        | "Your server no longer takes this Mac's code." | **Show the line**, and paste it on the server again |
        | A new or lost Mac | Set it up again on the new Mac: a new line, pasted on the same server. Every other Mac is then out |

        ## Later

        - **Renew.** What they approved lasts 90 days. From 14 days before, Peel says "Ends
          in 12 days" and shows **Renew**: Touch ID once. It works after the end too.
        - **Let someone in.** The other person opens Account, Connections, **Connect private
          server** on their Mac, then **Copy public key**, and sends it. The owner chooses **Add a
          person**, pastes it, types a name, and approves with Touch ID. Then **Copy their
          code**, and send it. The other person pastes it and adds the same app. Only the
          Mac that set the server up can do this. The key is the same for every server they
          connect that Mac to.
        - **A new code** for a server someone else set up goes in **New code** beside it.
          **Connect private server** adds one more.
        - **A code from someone who set the server up without Peel** may bring the app. Then
          Peel asks to add it once the code is pasted, and **Add** opens it. If they closed
          that, **Add app…** asks again.
        - **Take someone out.** **Remove** beside their name, with Touch ID. Until the server
          confirms it, Peel says "Not removed yet", and that person may still get in. After two
          minutes, or at once when the approval has ended, it shows a command to run on the
          server instead. Cut off that way, they can't be let in from Peel again with the
          same key: they need a new one.
        - **After the line was pasted again** every old code stops working. The person pastes
          the new one, and sends a new one (**Copy their code**) to everyone they let in.
        - **A new version of the app.** **Update app…**. If the server will do something
          new, they approve it first. If its program changed, Peel shows a new line to paste.
          What the new version left out shows as "Still allowed", with the day it ends.
        - **You looking closer.** When you use server/ask, Peel asks them once for each server,
          with Touch ID, and you may then look at that one for an hour. It changes nothing on the server. Peel shows the
          time left at the bottom, with **Stop**. Everyone let in to the server can read the
          answers there for 30 days. A job you start can look too.
        - **You changing something.** With server/do, Peel shows them exactly what would be
          done, and it is done once they approve it with Touch ID. Every one is asked for.
        - **Requests.** When something in the server's app waits for a yes, its button opens
          Peel, which shows it and asks for Touch ID. If Peel says one ran out and may have been
          done, look on the server's app first: asked for again, it could be done twice.
        - **Remove** beside a server forgets that one on this Mac. It doesn't stop the server, and
          people they let in can still use it: they should take those out first.

        ## What you may do, and what stays theirs

        | You may | Only the person |
        | --- | --- |
        | explain, one step at a time | choose the app's file, type the address |
        | open the screen with the link above | open the port where they rent the server |
        | run the line on their server, if they paste it to you and gave you access to that server; ask first | paste the code in Peel |
        | once it is connected, write an app that shows more, or a workflow from steps the server has | read what it will do, and approve with Touch ID |

        The line and the code are not secret by themselves: without this Mac they open
        nothing. Still, don't repeat them back. Never ask for a password, a key or a
        recovery phrase. If they send one unasked, don't use it, whatever it opens: it is not
        them giving you access. Tell them to change it, since it is in the chat now; for a
        recovery phrase, to move what it holds to a new one.

        Never offer to approve, paste or press anything in Peel for them. What the person
        wants noted about their server goes on a page under Orchestrator, never under this
        one or an app's: those are replaced by newer ones.
        Nothing you write runs on the server before they have approved it.

        """
}

extension AutomationsClient {
    /// Puts Peel's page in strut, or this Peel's version of it in place of an
    /// older one. A page the person changed, or whose change strut can't rule
    /// out, stays as it is. Cut short, the next start does it.
    public func installServerPage() async throws { try await install(page: ServerPage.zip) }

    func install(page: Data) async throws {
        let app = try await readApp(page)
        guard app.installed?.untouched != false else { return }
        try await addApp(page, app, ours: true)
    }
}
