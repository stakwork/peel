# Setting up a person's own server

A person connects a server of their own with one line pasted on it. Everything
else happens in Peel, and no secret is ever shown. The server's half is
strut-run (`strut-rs`, its `docs/FORMATS.md`); [server-tunnel.md](server-tunnel.md)
is the connection, [strut-run.md](strut-run.md) approving a request.

**Status (2026-12-23).** Built, on the Mac, and tried hidden against a throwaway server set up
by the pasted line (Touch ID answered by the driver): setting up, adding and removing a
person (who connects from their own Peel), renewing, the app's updates (one that adds a pass and a
workflow too), and a request made in the app, approved in Peel and done by the server. Not tried:
Touch ID itself, and Jamie answering from its page with a real model.
Peel knows no kind of server: what one can do comes from its app.

## What the person does

1. **Set up a server** (Account, Connections, Private server) and picks the app's file.
   Peel shows who the file says made it, its fingerprint and where the program for
   the server is downloaded from. They type the server's address.
2. Peel shows **one line**. They paste it on the server and open its UDP port.
3. The line ends with a code. They paste it in Peel.
4. Peel shows what the server can do, what it will do and until when. **Approve**
   asks for Touch ID once. The app is added. **It will** is what runs by itself, and nothing else;
   **Asks you first** is the rest, and each run of it needs a request approved. What changes
   something shows its maker's words for each step with the step's own name beside them.
   **Still allowed** is what an update left out: it was approved before, and goes on until the day beside it.
   **People** is who the list being signed lets in.
   **Show details** has the bound itself, as the server holds it, and each workflow's
   steps and how often it runs, whatever the app's file says of itself above it.

The line runs the maker's program on the server before anything is approved, and the
approval doesn't limit that program: pick only a file from someone trusted.

**Add a person**: the other Mac's Connect private server shows its public key;
the owner pastes that, names them, Touch ID, then sends them the code from Copy their code.
**Renew** shows from 14 days before the end of the 90, and works after it.
Someone removed shows as **Not removed yet** until the server says it has the new list,
and after two minutes with a command to run there. Past the 90 days the command shows at
once: no new list can be signed before Renew, and the server may still let them in.
Someone cut off with that command can't be let in from Peel again with the same key: they need a new one.
**Update app…** asks for approval again when what the server does is new, and shows
a new line when its program is.

**Remove** forgets the server on this Mac only: people let in can still use it, so take them
off first. It says so wherever it is (on the approve screen without "Remove them first": they
aren't listed there), and when someone removed may still get in. One cut short
by a quit is finished at the next start, or as soon as the Keychain can be read.

There can be several (server-tunnel.md, "Several servers"): each has a line, a key and an
approval of its own. When its app already works with another server it stays there, and
**Use here** moves it. With another version of it, that one shows first, to replace the one that is there.

Only the Mac that set the server up can do any of this. A lost Mac: set it up again
from the new one, with a new line on the same server. Any new code, even from the same
server, is approved again before an app gets it.

## How it works

| | |
| --- | --- |
| `ServerFile`, `PackageZip` | `server.json` out of the app's zip, held to a strict form: everything in the line is checked before a person pastes it in a shell. The zip is believed only when it is byte for byte what strut read (the same digest) |
| `ServerSetup` | the record (`Profile.serverSetup`), kept before each next step, so Peel can quit at any of them. Its `stage` picks the screen. No secret in it |
| `Profile.serverOwner` | the Ed25519 key the server obeys: made for this one server, in the Keychain behind Touch ID |
| `ServerSigning` | everything one Touch ID signs, made before it asks, and read back as the server will |
| `ServerOwner` (PeelAgent) | the steps, over the record, the key and the tunnel |
| `AppModel+Server`, `ServerSetupViews` | the tunnel's life and the screens |

**What is signed.** A permission for this Mac (90 days); the very `secret` body the server
offered; the workflows from the app's file, never one the server sent; the list
of people, whole. A version is one above the highest of what the server has and
what was signed here. What was signed is kept before it is sent, and sent again as it is.

**What an update leaves out** goes on under the permission it was signed with: signing the
rest takes nothing back. The record keeps each such workflow until that permission ends
(`Approved.dropped`), so every approval until then says so, and one that comes back
goes on from its version there. To stop one sooner, its maker
gives the workflow a new version that does nothing.

**What an offer must be** before it is shown: signed by the key in the code, for
this Mac's own record (`trust`), with the name, steps and limits in the app's file.

**A file is refused** when a pass, a title or a step's words show nothing, or when a `look`
workflow says what it changes: no server takes that one. A file approved before these rules
still renews, and its people still change; only a new file is held to them, and a request.

**The connection for apps.** While strut has the code, the tunnel keeps its port: between two
tunnels strut forgets the code first, and only then the old one ends. strut gets the server's code only once the person
approved (`ServerOwner.allows`). A server connected by hand has no
owner here, and works as before.

**Approvals.** `RunServer.own` is what was set up here, with its own key;
`RunServer.door` is the way to it, only while Peel's own tunnel runs. A link says
which request, never where.
A request approved and sent with no answer may have been done. Once its time has ended Peel says
so, while it runs, instead of only asking for another: that one could be done twice.

**The code** of a server set up here never says what may be approved: one with an
`approval` in it is refused (`ServerProblem.notItsCode`). Any code with a name in it twice is no code.

**People.** The key another Mac shows is two, `<tunnel>:<approval>`: only the first goes
on the list, or it is given alone. Someone let in only looks, and can ask; their code has no `approval`.
Someone taken off is out once the server's own signed word (`info.macs`) has reached the
version signed here, in words from after they were taken off (`at`), so older ones shown again
prove nothing. The server's clock may be five minutes behind this Mac's. Further behind, it only
takes longer: the server says it anew every hour. After two minutes without it, the program that hands over the list may
be holding it back: Peel shows the command that takes them off on the server.
The command goes by their key, never by name: a name there can be nobody's by now, or
another's. It keeps the key out for good and drops it from the list of who was let in there by hand.
Nobody can be let in as `my-mac` or `my-mac-2`, this Mac's own names there.
Past the 90 days the row stays until Renew: the server empties its list by its own clock, but its
signed word can come before that, or without it (a full disk), so it proves nothing.

**The line pasted again**, as often as one likes, gives a new token: every older code
stops working, so everyone let in needs a new one too.

**`peel://server`** opens the screen and carries nothing (`ServerScreenLink`).

## Jamie's page

`ServerPage` is the Concept page "Your Own Server", a strut package of one page
inside Peel. `installServerPage` compares its digest each time the agent's
bridge starts, and replaces an older one. A page the person changed, or whose change
strut can't rule out, stays. A page of the person's own under it
keeps the older one too (docs/add-app.md, "Replacing"), so it tells Jamie to put notes elsewhere. The orchestrator's prompt says to read it first. Its buttons are held to
the app's own by `ServerPageTests`: change both together.

## What it can't do

- Tell a closed port from a wrong address: there is no answer either way, so Peel says both.
- Check who made an app's file. It shows the fingerprint.
- See through a server whose administrator lies: it can show anything. It gets no
  key of the person's.
- Take back a code from someone at once: the list without them has to reach the server first.

## Trying it

With Docker, and a throwaway server from strut-run's `demo/check-setup`. A Mac can't
reach a container's own address: publish the UDP port on 127.0.0.1 and type
`127.0.0.1:<port>`. The line downloads from the address in the app's file; for an
unpublished file, change that address in the pasted line (`{"server": "line", "file": …}` writes
it out, an update's too). `scripts/check-app.sh` with the
`server` steps (`OffscreenDriver`) does it hidden; Touch ID is answered no until
`{"approval": "present"}`. `{"page": "keys"}` sends what is typed next to the app's page, so its
own form can ask for something.
