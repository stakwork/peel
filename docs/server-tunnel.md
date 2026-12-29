# A person's own servers

An app on Peel's strut can use a server of the person's own, one that has no
public address for it: a machine with a Lightning node, say. Peel holds one
private connection to it, and the app reaches it as an address on this Mac.
There can be several, each with its own app, approvals and connection.

**Status (2026-12-28).** Built: the tunnel, Account > Connections >
Private server, adding a server's app from a file or from the server itself, and several servers at once. The person's
approvals (Touch ID) go through the same tunnel: docs/strut-run.md. Setting a server up
from Peel is [server-setup.md](server-setup.md); this page is the connection, and a
server someone else set up.

## What the person does

1. Connect private server shows this Mac's public key. They give it to whoever
   runs the server (who pastes it in Add a person, or gives it to the server's own command).
2. They get a code back. They paste it, and the row says Connected, and what this
   Mac may approve there, or "View only".
3. If the code names the server's app, Peel gets it from the server and asks "Add …?".
   Add opens it. Asked once for each code; after a no, Add app… gets it again. With an
   app already there, Update app… picks a file, and pasting the code again asks again.
   With a code that names none, Add app… picks a file (docs/add-app.md).

New code takes another code for that server. Connect private server adds one more. The
public key it shows is the same for every server, so someone who has it needs only a new
code from the next one. Remove forgets that server's code and what may be approved there,
and with the last one this Mac's keys. The next Connect private server then makes new ones.

## Several servers

- **A name.** A server goes by its own name. When another here has that one already, Peel
  asks what to call it on this Mac. That name is what every screen, the approval, Touch ID
  and the assistant say; what is signed has the server's own, which the approval and Touch ID show beside it.
- **The same server twice** is refused, by the key it signs with.
- **An app reaches one server at a time**: the one it was added at (`ServerList`). Another
  server that has the same app says which one it works with now, and **Use here** moves it.
  The panel of Add app… says what it stops working with. After its server is removed an
  app reaches none, until the person adds it at another. An app that is replaced at another server,
  or may still be going in, is not given back to its first one.
- **An approval is for one server.** What is signed names the server and carries the
  permission its own people gave, so another refuses it: they trust someone else, or it is not their
  name. Two servers with one name and one organization could not tell, so Peel does not take the second.
  One organization means the same keys, or one's trust record following the other's after a change of
  keys. Its name alone proves nothing: two that only share a name are two, and the second gets a name on this Mac.
- **The one server of a Peel before this** stays where it was in the Keychain, and needs no
  new code. The app that was there is its app.

## How it works

```
app page > strut > 127.0.0.1:port > peel-tunnel == WireGuard ==> the server's door
```

- `Tunnel/` is `peel-tunnel`: WireGuard (GotaTun, Mullvad's) and a TCP stack
  (smoltcp) in one process. There is no system VPN, network interface or route,
  so it needs no rights and should not clash with a VPN already running
  (untested beside one). It reaches the one address the code names.
- `ServerTunnel` starts it when strut starts and stops it with the account. Its
  settings, the key among them, go over stdin; it exits when that pipe closes.
  If it dies it is started again after 5 seconds, if it does not start after 10,
  and once more when the server has been silent for two minutes or longer.
- `ServerList` (`Profile.servers`, the Keychain) says which servers there are, their names here and
  which one each app reaches. Each has a tunnel of its own (`ServerState`), and its items under its id:
  `Profile.server`, `serverSetup`, `serverOwner`, `runStores`. The first one's id is empty,
  so its items are where they always were.
- `KeptServer` (`Profile.server`, the Keychain) holds this Mac's key for the tunnel and the server's code.
- `ServerCode` is the code: `srun1_` and base64url JSON, `{ url, token, server,
  key, tunnel: { address, peer, endpoint }, approval?, app? }`; `approval` is
  docs/strut-run.md's, and `app` the digest of the server's app, 64 hex. strut gets it as the secret
  `RUNNER_CONNECTION`, with `url` at the tunnel's port and none of the last three, for the one app that
  reaches that server (strut's `PUT /packages/<app>/secrets/<name>`): strut gives it to no other app. That keeps
  apart apps that play by its rules. An app's code runs in strut itself, so one that means harm could get at more: Add app says to trust who made it. The port
  is new each time, so the secret is written on each start, and taken out while
  there is no tunnel, also when this start can't open one: another program could
  have the old port by then. Once each time strut starts, Peel takes out all it had
  before, the one value for every app that an earlier Peel gave included.
- Changes to what strut knows go one after another (`ServersState.inTurn`), and an app that moves
  has no server until it has the new one.
- The code can't be read while the Mac is locked, and a tunnel lost in its sleep may be
  made again in a wake with the lid closed. strut has no server then, and Peel looks again
  every 10 seconds, so it connects by itself soon after the Mac is unlocked.
- The app is one object in the server's store, `servers/<server>/app.zip`, read
  through the tunnel with the code's token (`ServerTunnel.app`). A new version is a new
  file there and a new code: nothing updates by itself.

## What it trusts

- Anything on this Mac can connect to the port, a web page in a browser
  included. That is safe only while the door behind it refuses everything
  without the code's token, which a page does not have.
- At most 200 connections at once; the next waits. With the server away, each
  one is held for up to 20 seconds.
- The app runs code on this Mac, so the server alone never chooses it. Whoever makes
  the code puts the app's fingerprint in, away from the server, Peel reads no other app
  than that one (`readApp(_:named:)`), and nothing is added before the person's Add.
  The code a server prints by itself names none. One it was made to print could: then the
  person's Add is all there is, as with a file. For a server set up from Peel,
  what its code names is ignored: its app is the file the person picked.
- An app that asks for a server's code gets the code of the server it was added at, and Add app
  says so (Can use: Private server). With several servers, All apps does not add one: it can't tell
  which is meant.
- strut's steps ask Peel for a closer look, or for a change, through a second port, `LookDoor`, with
  a token of its own (docs/strut-run.md, "An hour of looking").
- Who may do what on the server is the server's to decide, from signatures.
  The connection alone gives no such right.

## Building

`scripts/stage-tunnel.sh` builds it once for this Mac (needs cargo), and again
after `Tunnel/` changes. Without it a development build has no Connect private server, and
a Release fails. Tests: `cargo test --release` in `Tunnel/`, and `ServerTests`.
