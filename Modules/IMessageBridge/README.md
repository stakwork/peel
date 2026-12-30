# iMessage bridge (optional module)

A background program for an always-on Mac that is signed in to iMessage in the
normal Messages app. It has its **own Sphinx account** and appears in Peel as a
contact, like the agent (`docs/agent-on-strut.md`). Nothing in the Peel app or
the root `Package.swift` depends on this folder: delete it and Peel builds and
behaves exactly as before. It uses Messages itself, not any private protocol
or third-party iMessage client.

```
Messages ──chat.db (read-only)──▶ imessage-bridge ──Sphinx DM──▶ Peel
Messages ◀──osascript (Messages app)── imessage-bridge ◀──reply in thread── Peel
```

## Status

| | |
|---|---|
| Incoming direct messages → Sphinx DM | built |
| Incoming group messages → Sphinx DM (sender and group name shown) | built |
| Reply in the thread → iMessage, direct chats | built, **not run on a real Mac** |
| Reply → group chats | built, off by default (`--allow-group-replies`), **not run on a real Mac** |
| Attachments, reactions, edits | out of scope. An attachment-only message arrives as `(attachment, not forwarded)`; reactions and edits are not forwarded |

## How it works

- **Incoming.** Polls `~/Library/Messages/chat.db` (read-only) for rows after the
  last one handled. Each message from someone else becomes a Sphinx DM to the
  paired account. The first message of an iMessage chat starts a thread in the
  DM (headed `[iMessage · <chat name>]`); later ones go in that thread. In a
  group each line is prefixed with its sender. The message `metadata` carries
  `{"peel":{"v":1,"source":{"kind":"imessage","sender","chat","chatGuid","group","rowid","sentAt"}}}`,
  so a client can show the source without parsing the text.
- **Outgoing.** A reply the paired account writes **inside a thread** is sent to
  that chat through the Messages app (`osascript`). The text and address are
  passed as arguments to the script, never spliced into its source. A message
  outside a thread is answered with a hint and not sent.
- **State** (`~/Library/Application Support/Peel/dev/<profile>/imessage/state.json`,
  owner-only): the thread ↔ chat map, the last row read, the allow-list.
  The first run starts at the newest existing row, so old history is not sent.
  A crash between a send and saving can repeat at most one message.
- **Allow-list.** Only the paired Sphinx account is acted on; everyone else's
  messages are ignored. Pairing replaces the previous account.
- Replies are sent on only when they arrive live. Replies written while the
  bridge was down are **not** sent when it comes back (they would otherwise be
  replayed from history, possibly long after).

## Setup

1. Build on the Mac (needs Peel's bindings, see the root README):
   check Peel out in a folder named `peel` (the path dependency `../..` takes
   its package name from the folder), then
   `cd Modules/IMessageBridge && swift build -c release`.
2. **Full Disk Access** for whatever runs the binary (Terminal while testing,
   or the binary itself for launchd): System Settings → Privacy & Security →
   Full Disk Access. Needed to read `chat.db`.
3. **Automation** permission: the first send asks to let the binary control
   Messages; allow it (Privacy & Security → Automation). Run `run` once by
   hand to see the prompts.
4. Make the bridge's account: in Peel make an invite, then
   `imessage-bridge signup <invite>` (or `-` to read it from stdin).
   The bridge appears in Peel as a contact.
5. `imessage-bridge status` lists the contacts the bridge knows (your Peel
   account is the inviter); `imessage-bridge pair <your pubkey>`.
6. `imessage-bridge run`. Options: `--poll <seconds>` (default 3),
   `--allow-group-replies`, `--profile <name>` (default `imessage-bridge`).

### Always on (launchd)

Save as `~/Library/LaunchAgents/dev.peel.imessage-bridge.plist` (fix the path),
then `launchctl load ~/Library/LaunchAgents/dev.peel.imessage-bridge.plist`.
It must be a **LaunchAgent** in the logged-in user's session (Messages and
Automation need a GUI session); give that binary Full Disk Access too.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>dev.peel.imessage-bridge</string>
  <key>ProgramArguments</key><array>
    <string>/usr/local/bin/imessage-bridge</string><string>run</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/tmp/imessage-bridge.log</string>
  <key>StandardErrorPath</key><string>/tmp/imessage-bridge.log</string>
</dict></plist>
```

The log holds row numbers only, never message text.

## Privacy

**iMessage content passes through this Mac in plain form**: the bridge reads it
from `chat.db`, then sends it to Peel as a Sphinx message (end-to-end encrypted
between the two Sphinx accounts, but readable by the bridge process and by
Peel). Your contacts' messages were end-to-end encrypted to *you*; this
re-sends them to whatever Peel devices hold the paired account. The bridge
account's twelve words sit in a plain owner-only file (the same development
profile the `peel` CLI uses): use a dedicated Mac, protect it with disk
encryption, and never reuse your own account as the bridge's.
Full Disk Access lets the process read all of your Messages history.

## Tests

Pure logic runs without Messages: row parsing, `attributedBody` decoding, a
`chat.db`-shaped SQLite file, thread mapping, allow-list, last-read tracking,
the script arguments, and the relay itself with both ends faked.
`cd Modules/IMessageBridge && swift test` (the tests need no Peel core, so they
also run on Linux).

## Peel side

No change to Peel. A message's `metadata.peel.source` is there for a future
client to show a source label or icon; it is plain text in the thread
until then. That was left out on purpose: the main app must not change when
this module is absent.
