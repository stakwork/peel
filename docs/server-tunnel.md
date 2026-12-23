# A person's own server

An app on Peel's strut can use a server of the person's own, one that has no
public address for it: a machine with a Lightning node, say. Peel holds one
private connection to it, and the app reaches it as an address on this Mac.

**Status (2026-12-22).** Built: the tunnel, Account > Connections >
Private server, adding the server's app from a file. One server at a time. The person's
approvals (Touch ID) are in [server-setup.md](server-setup.md), with setting a server
up from Peel; this page is the connection, and a server someone else set up.

## What the person does

1. Connect private server shows this Mac's name and public key. They send it to
   whoever set the server up (or give the key alone to the server's own command).
2. They get a code back. They paste it, and the row says Connected.
3. Add app… puts the server's app on Peel's strut (docs/add-app.md).

While the server refuses or does not answer, New code takes another code for the
same key. Remove forgets the code and this Mac's key. The next
Connect private server makes a new key.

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
- `KeptServer` (`Profile.server`, the Keychain) holds this Mac's key and the code.
- `ServerCode` is the code: `srun1_` and base64url JSON, `{ url, token, server,
  key, tunnel: { address, peer, endpoint } }`. strut gets it as the secret
  `RUNNER_CONNECTION`, with `url` at the tunnel's port and no `tunnel`. The port
  is new each time, so the secret is written on each start, and taken out while
  there is no tunnel, also when this start can't open one: another program could
  have the old port by then.

## What it trusts

- Anything on this Mac can connect to the port, a web page in a browser
  included. That is safe only while the door behind it refuses everything
  without the code's token, which a page does not have.
- At most 200 connections at once; the next waits. With the server away, each
  one is held for up to 20 seconds.
- The code never says what software to run here. The person picks the app's
  file. Any app that asks for the server's code can use the server, and Add app
  says so (Can use: Private server).
- Who may do what on the server is the server's to decide, from signatures.
  The connection alone gives no such right.

## Building

`scripts/stage-tunnel.sh` builds it once for this Mac (needs cargo), and again
after `Tunnel/` changes. Without it a development build has no Connect private server, and
a Release fails. Tests: `cargo test --release` in `Tunnel/`, and `ServerTests`.
