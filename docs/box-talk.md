# Talk to Jamie on a linked box

> **Hive is gone from Peel (2026-12-07).** Peel no longer pairs with Hive,
> calls through it or links tribes through it; it links only to Stadeum
> servers, through their Jamie app ([box-link.md](box-link.md)). Where this
> file describes Hive (its pairing, its workspaces as peers, call tickets,
> tribe links), that is the record of what was built: none of it is in
> Peel.

Status (2026-11-30): **built** on the Mac, the iPhone and Android, all
merged. Work item 1 (Mac and iPhone) is stakwork/peel#643, checked
offscreen against strut `main` ("Built", below). Work item 2 (Android) is
stakwork/peel-android#159, with its JVM tests (peel-android's
`docs/phases/60-box-talk.md`). Neither has been heard on a real call with a
box yet, and the iPhone and Android have not been run on a device. Evan
took every default on 2026-11-30 ("Decided", at the end).

## Why

Talk to Jamie ([talk.md](talk.md)) is a live, end-to-end encrypted voice
call with an org's Jamie. Today it only reaches Hive workspaces:
`AppModel.talkHomes` is the development home plus
`stadeum.live.compactMap(TalkHome.init(peer:))`. A person linked to a
self-hosted Stadeum box ([box-link.md](box-link.md)) gets no Talk row,
even though the box runs its own voice service and strut. Group calls with
a box's Jamie already work ([jamie-calls.md](jamie-calls.md), "From a box").
Talk is the gap.

This plan adds a Talk row for each linked box that can take a call, on the
Mac, the iPhone and Android. It keeps box-link.md's ruling that **a box is
not a Hive org**: nothing here puts a box in `Stadeum.live`. A box's Talk
home comes from `Boxes`, beside Stadeum, as its group calls do.

## What the box already does: no strut, Stadeum or voice change

- **strut** (specs/API.md §15.2, `src/voice.ts`): `POST /voice/calls` with a
  person token forwards the body as it came to the voice service's
  `POST /calls`. strut adds `x-strut-actor: <the person>` and the shared
  `STRUT_VOICE_TOKEN`, then returns the service's status and body. With no
  `mode` in the body, it is a 1:1 call, the call Talk makes. The route
  already takes a box's person token: Peel's group calls use it
  (`BoxClient.startGroupCall`, checked live 2026-11-24). 503 means no voice
  service is configured (`STRUT_VOICE_URL` unset) or it is not answering.
- **The voice service** (sphinx-voice `src/calls-route.ts`, `memberCall`)
  serves Talk's contract (strut `plans/private-voice.md` §4.1) unchanged:
  `{ key, voice?, artifacts? }` in, `{ url, room, token, identity, agent,
  voice, encrypted }` out. `encrypted` is true exactly when a key came and
  the agent joined with it. The same server answers `GET /calls` (group
  calls) and `POST /calls { mode: "group" }`.
- **Stadeum** (`stack/stadeum.yml`, `voice`) runs that service in its 1:1
  mode (`node dist/one-to-one.js`), which also takes group calls. strut
  gets `STRUT_VOICE_URL=http://voice:8080` only when LiveKit's keys and
  `STRUT_VOICE_TOKEN` are set. Without them, calls are off and strut
  answers 503. The box's own Calls page already makes this 1:1 call from a
  browser.

So a box that can take a group call can take a Talk call. Peel only has to
ask.

## Which boxes get a row

A box gets a row when its `GET /voice/calls` answers **200**, which means
it has a voice service (D1). Peel already makes that read for group calls
(`Boxes.readCalls`, `BoxClient.groupCalls`). `BoxCalls` gains a `talk`
flag, true on a 200, whatever `group` says. The 1:1 mode uses strut's
recognizer for each turn and does not wait for the streaming one that
`group` tracks.

- **No row** for 503 (no voice service, or it is down), 404 (a strut from
  before the route) or 405 (a voice service from before group calls, which
  has no `GET /calls`; every Stadeum box has moved past it). These already
  read as `BoxCalls.noGroupCalls`.
- **When it is read:** as now (a chat opening, the Mac's call menu), plus
  when the iPhone's Apps tab and the Mac's Account › Connections show
  (`readCalls(ifOlderThan: 60)`), and once after a box is linked. A box not
  read yet has no row, so no row appears and then disappears. A read that
  fails keeps what was read before, as for group calls. A box that is down
  then says why when the call starts.
- **A box forgotten or let go** loses its row at once (`Boxes.forgetPlaces`
  already drops its `calls`). Boxes close with the account (not with the
  lock) and are read again once it opens and a screen asks.

## Where it shows, and its name

| | Workspace (today) | Box (new) |
|---|---|---|
| iPhone | Apps › Talk to Jamie, a row per workspace: its name, `@<id>` under it | The same section, after the workspaces, in the order You › Stadeum servers lists the boxes: the box's short name (`BoxLink.title`, "peel"), its host under it (`peel.stakwork.ai`) |
| Mac | Account › Connections › Hive workspaces: "Talk to Jamie" on the row | Account › Connections › Stadeum servers: "Talk to Jamie" on the box's row, beside Open and Forget |
| Call screen | the workspace's name | the box's short name ("Jamie · peel" in the iPhone's call bar) |

- No new words. The rows, the button, VoiceOver's "Talk to Jamie on
  \<name\>", the context menu (New conversation, History) and the screen
  are Talk's as they are. History is kept by the home's id (below), so a
  box has its own.
- **The home's id** is `box:<BoxLink.url>`, the same way `CallStartSettings.jamie`
  and `BoxLink.home` name a box. A workspace's id is a slug and the dev
  home's is `@development`, so no two can be the same.
- **The Mac's button** is the Hive row's `TalkButton`, moved out of
  `StadeumSection.swift` so both rows use one button (AGENTS.md, "Reuse
  before you write").

## How a call starts: as the box's member

1. The row's tap calls `TalkStore.talk(to:)` as today. The screen shows at
   once, saying it is calling.
2. `TalkStore` starts a box's home through `Boxes`, not through
   `TalkHome.startCall`. It gets a start hook (`TalkStore.start`, set by
   `AppModel`, as `otherCall` and `groupCallsLeft` are set now), which
   sends a box's home to `Boxes.talk(_:voice:)`.
3. `Boxes.talk` runs `asMember`: it uses the token kept for the box, and on
   a 401 (`BoxClient.TokenRefused`) renews it once and asks again. A box
   that no longer links the key, or that refuses a fresh token, is let go
   and said once (`notice`), as everywhere else.
4. Inside it, `BoxClient.talk(_:voice:)` sends
   `POST <box>/voice/calls { key, voice, artifacts: true }` through
   `asPerson`: `Web.requestStrut`, the token as `Authorization: Bearer`,
   never in an address, and no redirect followed. The body is
   `TalkHome.callBody`, and a fresh key is made for each try
   (`TalkHome.newKey`). The answer goes through the same checks as an org's
   (`TalkTicket(reply:home:key:)`, `TalkRefusal` in the box's words), so
   neither request can drift from the other.
5. The room is joined as today (`CallProvider.talk`, `TalkSession`).

- **A box's `TalkHome` keeps no token.** It holds the box's address, name
  and id only. The token stays in `Boxes`, which reads the kept link on each
  start, so Try again after a renewal uses the new token.
- **The LiveKit server** is the `url` the box names: `wss://` anywhere,
  `ws://` only on this device. As for an org's home, the call-server rule
  does not apply. The box the person linked named it in answer to their own
  signed-in request. A Stadeum box's is `wss://livekit.sphinx.chat` unless
  its `.env` sets `LIVEKIT_URL`. (A group call is different: there the box
  must join the account's own call server, `BoxCalls.joins`.)
- **One call at a time** holds as today: no Talk during a group call, and
  the reverse (`CallStore.busy`).
- **A box forgotten or let go mid-call:** the call stays up until it is
  hung up (D4). Its room was joined with a LiveKit token, not the box's.
  Cards that open on the box then say it isn't linked here (below).

## End-to-end encryption

The same as an org's Talk call, with nothing new:

- Peel makes the call's key and sends it in the body. The box's voice
  service joins with it (`encryption`, the key string's UTF-8 bytes) and
  answers `encrypted: true`. Peel refuses any other answer ("can't make an
  encrypted call yet"), so a call never runs in the clear. It joins with
  `CallRoom.encryption(key:)`, DTX and RED off, and says when encryption
  fails (`TalkEncryption`).
- **Who could read the key:** it crosses TLS to the box, then goes from
  strut to the voice service over the box's own network. Whoever runs the
  box can read it, just as whoever runs an org's home can (talk.md, "Step
  2"). For a self-hosted box, that is its admin. The LiveKit server
  forwards only ciphertext. The room name, the identities and the
  `lk.agent.state` and `voice` attributes stay in the clear in LiveKit's
  signaling, as today.

## Jamie's cards

A Talk call asks for cards (`artifacts: true`), and the box's voice
service sends them as it does for an org (`sphinx.artifacts`, strut's
`ArtifactRef`s, sphinx-voice `src/artifacts.ts`).

- **Read against the box Peel called**, not against a box the payload
  names. `TalkArtifacts.batch(_:on:)` takes the home: a workspace's id, as
  today, or the box's address. A box's entries go through
  stakwork/peel#637's `AgentArtifact(strutEntry:box:)`, so each card's
  handle is `.box(<home's address>, …)`: a file or app on that box only.
- **Opened as anywhere else:** `AgentArtifactLine` (which `TalkArtifactRow`
  draws) opens a `.box` handle on a linked box as its member. That is #637's
  `Boxes.page(showing:title:)`, the token checked first, in the Talk
  screen's own sheet on the iPhone (`talkOpener`) and the web pane on the
  Mac. A box no longer linked shows "\<host\> isn't linked here".
- An https link card opens as it does today.
- **Why the home and not the payload:** anyone holding the LiveKit server's
  API key can join a room, and a box's key is often the central server's.
  Reading every card against the box Peel itself called means a card can
  open nothing but that box's own files and apps, as the member.

Cards are in (D3), on #637, which has merged.

## The three apps

| | Mac | iPhone | Android |
|---|---|---|---|
| Row | Connections › Stadeum servers, the box's row | Apps › Talk to Jamie | Apps › Talk to Jamie (the Dashboard's Apps row shows with a box that talks) |
| Name | the box's short name | short name, host under it | short name (`BoxLink.shortName`), host under it |
| Start | `Boxes.talk`, `asMember` | the same | `BoxesModel.asMember` around the box's `POST /voice/calls` |
| Cards | the web pane, on the box | the Talk screen's sheet, on the box | the Talk screen's page host, on the box (`AgentArtifact.boxEntry`, `BoxTarget`) |

## Work items

Separate PRs. None is stacked: each starts from its repo's `main`. No
strut, Stadeum or sphinx-voice PR.

1. **peel: Talk on a linked box, Mac and iPhone** (one PR, D5), from
   `main`, which has stakwork/peel#637 (D3).
   - PeelCore: `BoxCalls.talk` (from `groupCalls`: a 200), the box's
     `TalkHome` (id `box:<url>`, no token), `BoxClient.talk` (over
     `asPerson`, `TalkHome.callBody`, `TalkTicket`, `TalkRefusal`), and
     `TalkArtifacts.batch(_:on:)`.
   - PeelUI: `Boxes.talk` (as the member), the box rows in
     `AppModel.talkHomes`, `TalkStore.start`, and the reads when Apps and
     Connections show.
   - Mac: `TalkButton` moved, shown on `BoxRow` when the box talks.
   - iPhone: `TalkRow`'s caption, the host for a box. `TalkSession` reads
     cards on the home.
   - Tests:
     - `BoxCallsTests`: a 200 talks, 404, 405 and 503 don't.
     - `TalkCallTests`: a box's request goes to its address with the bearer
       and the same body, the same ticket checks, and a 401 is
       `TokenRefused`.
     - `BoxesTests` on a stand-in box: a 401 is renewed once and posted
       again with the new token; a box let go is never posted to; a box
       with no voice service has no row; a forgotten box's row goes.
     - `TalkArtifacts`: a box's entries resolve on that box only.
   - Check: a local strut with `STRUT_VOICE_URL` and sphinx-voice's 1:1
     mode beside `livekit-server --dev` (talk.md, "Trying it locally").
     Link it as a box from a development profile (box-link.md, "End to
     end"), then use `scripts/check-app.sh` for the row and the start.
     Audio needs Tom at the Mac.
   - Risk: high (a token sent to a server, a server's JSON, keys).
   - Updates talk.md (where it is, the box's path), box-link.md's
     "Decided" (Talk now reaches a box, still never through
     `Stadeum.live`), `AGENTS.md` and this file.
2. **peel-android: Talk on a linked box.** Built: stakwork/peel-android#159,
   phase 60 (`docs/phases/60-box-talk.md` there). Independent of 1: it starts
   from peel-android's `main`, which already has box group calls (phase 56)
   and box cards (phase 58).
   - `BoxCallStatus.talk` (a 200).
   - `TalkHome` for a box (id `box:<url>`, the short name).
   - `TalkStore` starts a box's home through `BoxesModel.asMember`.
   - `Stadeum.showsApps`, or what replaces it, is also true with a box that
     talks.
   - `AppsScreen` lists the boxes' homes after the workspaces'.
   - `TalkSession` reads a box's cards with `AgentArtifact.boxEntry`
     against the home's address.
   - The Talk screen's page host closes a box's page when the box goes, as
     `MainTabs` does (`BoxesModel.shows`).
   - JVM tests, as `TalkTest` and `BoxCallsTest` do now.

Not in this plan: payments for Talk on a box (step 3's 402 is said as
today if a box ever answers it), sealing the key to an attested box
(private-voice.md, step 4), Talk from anywhere else (the agent DM, a
chat), or a box in `Stadeum.live`.

## Built: work item 1 (2026-11-30)

As planned, with these choices made while building:

- **One request for both homes.** `TalkHome.call` makes the key, sends the
  body and checks the answer; an org's `startCall` and a box's
  `BoxClient.talk` each only say how the body is posted. A box's
  `TalkHome` has no token (`Access.box`, beside an org's
  `.token`), and `startCall` on one refuses without asking. Its id is
  `BoxLink.peer`, the one `box:<url>` its pages and a tribe's Jamie row
  use too, and its name is the call menu's (`JamieChoices.name(of:)`), so
  two boxes with one short name stay apart.
- **`TalkStore.start`** is the hook: an org's home through its token, a
  box's through `Boxes.talk`, which `AppModel` sets.
- **Read once after linking** inside `Boxes.accept`, so the row shows on
  either device without a screen asking first. The screens read through
  `AppModel.readCallBoxes` (the minute's rule), and `calls` is written only
  when what a box said changed.
- **`TalkArtifacts.batch(_:on:)`** replaces `batch(_:workspace:)`; the
  `decode` wrapper, which only the tests called, is gone.
- **The iPhone's Talk sheet** closed a page when the workspaces changed
  and never when a box went: it now closes one whose workspace or box is
  gone (`AppModel.stillShows`, which `MainTabs` uses too). The call stays.
- **Talk history** is kept per home id in a file named by the id made
  safe, so two ids could share a prefix (`box:https://a.example` and
  `box:https://a.example/lab`): a session is now read only for its own id.
- **The Mac's `TalkButton`** is its own file, on both rows.
- **A 401 to a renewed token no longer lets the box go** (`Boxes.asMember`,
  found in review). strut's `/voice/calls` passes on the voice service's
  own status, and the voice service answers 401 when strut's shared
  secret is wrong (a half-rotated `STRUT_VOICE_TOKEN`). The renewal had
  just proved the link, yet Peel took the second 401 for an unlink and
  forgot the box, which the read after linking would do seconds after the
  person linked it. It is now said ("<box> did not accept your sign-in")
  and the box kept; a renewal's `403 not_linked` still lets it go.
- **A box forgotten while Talk is calling** joins no room (`Boxes.talk`
  checks again once the box answers); forgotten once the call is on, the
  call stays (D4).
- **Words:** none new.

Tests: `BoxCallsTests` (a 200 talks, ready or not; 503, 404 and 405 don't),
`TalkCallTests` (a box's home has no token and asks nothing alone; a box's
call goes to its address under its mount path with the bearer, the same
body with no `mode`, the same checks, refusals in its name, a 401
`TokenRefused`), `TalkArtifactsTests` (a box's cards open on that box only,
whatever the payload names), `BoxesTests` on stand-in boxes (a row once a
box says it takes calls, read as it is linked, in link order, none for one
with no voice service, gone with it; the call as the member, a 401 renewed
once and asked again with the new token, never to a box forgotten or let
go). The read after linking was checked to fail its test when taken out.

Checked offscreen (`scripts/check-app.sh`, development profile `boxtalk`,
its server unreachable) against strut `main` (40ff08b3) from source on
loopback, `STRUT_VOICE_URL` pointing at a stand-in for the voice service
(GET `/calls` 200 `{ group: false }`; POST `/calls` a ticket for a LiveKit
address nobody listens on, so no microphone is asked and nothing plays):

1. The box's `peel://strut/link` (a challenge minted for `alice`) and Link:
   `POST /people/link 200`, then Peel's own read, `GET /voice/calls 200`.
   Account › Connections › Stadeum servers showed "127.0.0.1, As Box Talk"
   with **Talk to Jamie**, Open and Forget.
2. Talk to Jamie (the drive's `box-talk`, what the button does):
   `POST /voice/calls 200` through strut. The voice service got the person
   (`alice`, from the box's token), strut's shared secret, and Talk's body
   (`key` of 32 bytes, `voice: af_heart`, `artifacts: true`, no `mode`).
   Peel took the ticket and joined: "Could not connect to the call", as
   the stand-in meant.
3. A second run opened Connections (its read made the row), started the
   call, then forgot the box: the call stayed on, and the row went.

Not checked: audio with a real voice service and LiveKit (needs Tom at the
Mac), Jamie's cards on a live call, the iPhone app (built for the
simulator, not run).

## Decided (Evan, 2026-11-30: "go with all the defaults")

- **D1. Which boxes get a row:** any box whose `GET /voice/calls` answers
  200, meaning it has a voice service, whether or not it is ready for
  group calls.
- **D2. A box's name on the row:** its short name, `peel`, with its host
  under it, as Stadeum servers and the box cards name it.
- **D3. Jamie's cards on a box's call:** shown, opening on that box as the
  member, reusing stakwork/peel#637 (merged 2026-11-30).
- **D4. A box forgotten or let go during a call:** the call stays up until
  it is hung up. Only the row goes.
- **D5. Mac and iPhone:** one PR. The model is shared, and each app
  changes only a row.
