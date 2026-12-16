# Jamie in tribes from Peel

> **Hive is gone (2026-12-07).** Peel no longer pairs with Hive, so a
> tribe's Jamie is the Jamie of a Stadeum server Peel is linked to (a
> box), and nothing else. What is built now is "From a box", "One Jamie"
> and, for a box's posts, "Proposals in a tribe". The rest of this file
> (Hive's routes, Stadeum's orgs, the device credential, "someone else's
> Jamie") is the record of how the row came to be: none of that code is in
> Peel. A Jamie that Hive left in a tribe is another Jamie there, which
> its owner's Peel says and removes ("One Jamie").

Status: Peel's side built 2026-10-29. It waits for Hive's routes to be
switched on (`JAMIE_SERVICE_TOKEN`, `JAMIE_SPHINX_PUBKEY`) and for Jamie's
account to run. Not yet checked in the running app. Who is asking
(below): Peel's side built 2026-11-02 on sphinx-rs v0.8.41; it needs a
tribes server with sphinx#419 and Hive with #5688, and is safe without
either. From a box (below): Peel's side built 2026-11-20 against strut
#787; it needs a box whose Sphinx daemon runs stakwork/sphinx#440 in
`DAEMON_REPLY=strut` mode. A box's deliverables as cards: Peel's side
built 2026-11-30 (below, "From a box", "Deliverables"). A box's proposals
as cards, decided on the box: Peel's side built 2026-11-30 on the Mac and
the iPhone (below, "From a box", "Proposals"; docs/box-proposals.md).

A tribe's owner links the tribe to one of the orgs Peel is paired with
(Stadeum). From then on anyone in the tribe can write `@jamie …`, and
Jamie, that org's orchestrator, answers in the tribe with its
deliverables. A turn runs as the person who asked when the tribe tells
Jamie who is speaking and Stadeum knows them; otherwise as the owner
("Who is asking", below; built 2026-11-02).

- The design is Hive's `docs/plans/jamie-in-tribes.md`.
- Hive's routes are stakwork/hive#5667.
- Jamie is one ordinary Sphinx account in every linked tribe, run by
  stakwork/sphinx `wasm/daemon` (#401).
- Who is asking is stakwork/sphinx `docs/tribe-sender-identity.md`:
  sphinx#419 (the tribes server's `ShowSenders` and `SentBy`, sphinx-rs
  v0.8.41's `showSenders`) and hive#5688 (the turn as the asker, and
  `POST /api/strut-devices/sphinx`).
- The twin of this file is `jamie-calls.md`: a call with Jamie in it.

## What the owner does

1. Opens the tribe's details. A **Jamie** row is there for its owner only
   (`AppModel.offersJamie`: the owner, still in it, on a tribes server Hive
   can name).
2. Picks one of their orgs, one of their boxes, or **No Jamie**. When the
   tribe has no Jamie yet and its app or second brain is on one of their
   orgs (or, with no such org, on a box), **Add Jamie from Acme** links it
   in one tap.
3. In a private tribe, Jamie asks to join a few seconds later. Peel
   approves it without asking.

With no pairing, or a revoked one, the row starts Hive's pairing (Connect
Stadeum) and shows the code in place; with no pairing and a box linked,
the row offers the boxes and leaves Stadeum to Account › Connections (You
› Stadeum on the iPhone).

Everyone else in the tribe only types `@jamie`.

## Hive

Every route takes `Authorization: Bearer hivedev_…`, the device credential
(`HiveLink.credential`).

| Route | Answer |
|---|---|
| `GET /api/strut-devices/tribes` | `{ jamie: { pubkey, alias }, tribes: [{ pubkey, host, name, workspace, org, createdAt }] }` |
| `POST /api/strut-devices/tribes` with `{ workspace, tribe: { pubkey, host, name } }` | `{ jamie, tribe }` |
| `DELETE /api/strut-devices/tribes/<pubkey>` | `{ unlinked: true }`, or 404 when the person has no such link |
| `POST /api/strut-devices/sphinx` with `{ pubkey, token }` | `{ linked: true }`; 400 a token that does not verify; 409 `{ error }` the key is another Hive user's, or the person has another |
| `GET /api/strut-devices/peers` (the daily renewal) | carries `sphinx`: whether Hive knows the person's Sphinx key |

`workspace` is a `HivePeer.id`, the org's central workspace.

What Peel says when Hive refuses:

| Hive answers | Peel says |
|---|---|
| 503 | "Jamie isn't switched on in Stadeum yet." |
| 409 | "Someone else already linked this tribe to an org." |
| 401 (a revoked device, or a Hive without the routes) | "Stadeum didn't accept this device for Jamie. If it was disconnected in Stadeum, connect it again." |
| any other error, 403 included | "Stadeum could not add Jamie: <Hive's error>." |
| 200 that names a key that is not one, or another tribe | "Stadeum's answer about Jamie could not be read." |

The picker puts "Could not add Jamie." (or "remove") in front of these.

## Peel

**The Hive client** (`Sources/PeelCore/Hive.swift`), beside `startCall`:
`HiveClient.jamieLinks`, `linkTribe` and `unlinkTribe`, with
`JamieAccount`, `JamieLink` and `JamieLinks`.
- Keys are kept in lower case.
- A listed link Peel could not use is left out: a key that is not one, or
  a workspace id strut would not take.
- A DELETE that Hive answers 404 "Tribe not linked" is unlinked already,
  from the person's other device. Any other 404 (a proxy's, a Hive without
  the route) is a failure.

**Stadeum** (`Sources/PeelUI/Stadeum.swift`) keeps what Hive last said:
- `jamieLinks`, read by `readJamieLinks`. It is read each time a tribe's
  details open and each time an approval needs it, so the person's Mac and
  iPhone show the same pick. It is never kept on disk.
- `setJamie(_:for:)` links or unlinks. A read Hive answers after a link or
  unlink made here does not overwrite it, and the next read asks again.
- A pairing made again, perhaps as another person, forgets them.
- `jamiePick(of:)` is the picked peer id, "" for No Jamie, nil before Hive
  has answered.
- `jamieOptions(for:)` lists each live org, then No Jamie. An org the tribe
  is linked to that this device no longer pairs is listed too, so the row
  says what is true.

**The picker.** It is `TribeJamieSection` in the Mac's `TribeDetails.swift`
and `TribeJamie` in the iPhone's `ChatDetails.swift`, over one model,
`TribeJamiePicker` (`TribeForms.swift`).
- A pick applies at once.
- Hive's refusal is shown in place.
- The check is always on the real link. The org a call would bring Jamie
  from (`HivePeer.jamie`, the tribe's `app_url` or `second_brain_url`) is
  offered as the one-tap button, `AppModel.jamieSuggestion`, and never shown
  as picked.

**Approving Jamie** (`AppModel+Jamie.swift`, `Engine.approveWaitingMember`).
- It starts on every member request in a tribe this account owns, live or
  from history. It needs Stadeum to say this person linked the tribe. The
  links are read again unless read in the last minute, and again when that
  minute's read does not name the tribe, since it may have been linked on
  the other device just now.
- A request that arrives while a check of the same tribe is under way is
  looked at again once that check ends.
- Each approval goes at most once a session: another would cost the
  tribe's price again.
- The request carries only an alias. So the engine asks the tribes server
  who waits and approves the entry whose key is Jamie's, by key.
- It asks up to three times, five seconds apart, in case the server lists
  the request after it arrives.
- A failure shows above the tribe's composer. The owner can still approve
  in Members.
- **The request's row.** An answer on its way shows on the request's row
  in place of Decline and Approve ("Approving…"), whoever sent it: the
  owner, or Peel for Jamie. The engine keeps each answer sent this session
  under its request (`Engine.joinAnswersSent`, from the moment it goes;
  one that could not be sent is taken back), and the model takes it after
  each answer sent or refused (`AppModel.joinAnswers`). The row reads it
  until the tribe's copy of the answer is stored, which is what it showed
  before. Until 2026-12-03 only a click on that row said so, in the row's
  own state: Peel's approval of Jamie left the buttons live until the
  tribe's copy came, and a click then was refused as already answered,
  said only above the composer, with the buttons back. A click in the
  moment before the model has taken Peel's own answer is still refused by
  the engine, but is no failure: the row then says "Approving…".
- **Someone else's Jamie.** Hive gives a tribe to whoever links it first,
  and cannot tell who owns it. So Jamie may ask to join, or sit in a public
  tribe, for an org the owner did not pick. Peel never approves that one.
  It says so above the composer when the request comes, and the Jamie row
  says it too (`AppModel.othersJamie`, from Jamie's key on the tribes
  server's list): approving or keeping it sends what is said in the tribe
  to that org.
- **Never the person's own, leaving.** Taking Jamie out (No Jamie, or a
  move to a box, which unlinks the org after the box took the tribe)
  leaves Hive's Jamie on the tribes server's list for a moment with no
  link of the person's: Hive tells it to leave, and the server drops it
  when it does. Peel read that as someone else's Jamie and said so (found
  live on cabal.stadeum.ai, 2026-12-02, and on 11-26).
  - A Jamie the person takes out on this device is kept as leaving for a
    minute (`JamieApprovals.leaving`, `leaveTime`; set in `setJamie`
    before the removal is asked, since Hive may say the tribe is unlinked
    before its answer comes; let go when the removal is refused) and
    taken off the list Peel holds. In the tribe within that minute, it is
    not someone else's (`JamieApprovals.isOthers`, which `othersJamie`
    goes by).
  - Only that is left alone. Jamie asking to join is always said,
    whatever was just taken out: the owner's approval is what sends the
    tribe to that org. Jamie still in after the minute is said too: it
    did not leave, or someone linked the tribe since.
  - The person's other device keeps no such thing. There the box's
    Jamie's request starts the check while Hive's Jamie may still be on
    the list, so one found in the tribe with no link is looked at again
    ten seconds later, and only said if it is still there (`checkJamie`).
    That holds the tribe's check for those seconds: a request arriving
    meanwhile is looked at after.
  - Peel does not remove Jamie from the tribe itself: the owner's kick
    makes Jamie's service drop whatever link the tribe has when it lands,
    which could undo a link made again just after, and the tribes server
    counts a member out twice when the kick comes after Jamie's own leave.

**Who is asking.** The tribes server rewrites every message it forwards
as the tribe's, so Jamie sees an alias. Since sphinx#419 it tells a member
the owner marks, and no one else, who sent each one (a type-38 `SentBy`
after it), and Hive runs that person's `@jamie` as them when it knows their
Sphinx key and they are in the linked workspace (hive#5688): their actor,
their delegation, their access. Anyone else asks with the owner's, as before.
- **Identified.** Peel tells Stadeum the account's Sphinx key
  (`HiveClient.registerSphinx`, through `Stadeum.identify`) after a
  pairing, once each launch, and after each renewal while Stadeum says it
  does not know it (`sphinx: false`). The proof is the token the Sphinx apps
  sign for Hive's own Sphinx sign-in, made by the core's `signedTimestamp`
  with the account key (`Engine.sphinxProof`, signed half a minute back so a
  clock a little ahead of Hive's still passes). Linked, the link is kept as
  `identified` and Account › Connections (the iPhone's You › Stadeum) says
  so. A Hive without the route (404, or its middleware's 401) is asked again
  next time, as is one that fails. A 409 (the key is another Stadeum user's,
  or the person has another) is said once, in Hive's words, and that key is
  not asked about again on this pairing (`HiveLink.sphinxRefused`). Never in
  the pairing's way. The account key signs a memes server's sign-in
  challenge with the same scheme, and a Hive token is a 4-byte time, so
  Peel signs no challenge shorter than 8 bytes
  (`MemesServer.minChallengeBytes`; the real server's is the time in
  decimal, 10 bytes). The real fix is Hive's: a token bound to its purpose
  and audience.
- **The mark.** Linking marks Jamie (`AppModel.setJamie`, `markJamie`):
  once the tribes server lists Jamie in, confirmed (a public tribe a few
  seconds after the link, a private one once approved; the list is asked
  for every five seconds, a minute at most, a list that does not come
  asked for again as an empty one is, and again after the approval),
  the owner's Peel sends `ShowSenders(tribe, Jamie, on)`
  (`Engine.showSenders`, sphinx-rs's `showSenders`, over the tribes
  server's topic like the owner's other commands) and waits for the member
  list, which says it per member (`sees_senders`, `TribeMember.seesSenders`;
  absent is false). Unlinking sends it off once Hive has unlinked the
  tribe (`Engine.stopShowingSenders`), not waiting: the server drops the
  mark with the member anyway once Jamie leaves. An unlink Hive refuses
  leaves Jamie linked and marked.
- **Never a setting** (Evan, 2026-12-01). Jamie in a tribe knows who is
  speaking there; to stop it, take Jamie out. Until then a mark missed at
  linking left every turn there running as the linker for good: on a box
  (peel.stadeum.ai, "Sphinx & Stak") Jamie was approved in two of the
  owner's tribes in the same minute and marked in one, so a member's
  `@jamie` for a pull request ran as the owner and the PR came out as
  theirs. The owner's switch (Knows who is speaking) is gone with it.
- **Every connection.** As the account opens and on each connection,
  only while connected (the lists need it; on the Mac the account opens
  before the engine connects), one sweep at a time looks at every Jamie
  the person put in a tribe they own (`markLinkedJamies`, `JamieSweep`,
  `Engine.markSenders`): Hive's in each tribe the paired org links, and
  each box's in each tribe the person added there (its places). Each
  tribe's member list is read; Jamie confirmed and unmarked is marked,
  marked already gets no command. Nothing is recorded on the device: a
  mark missed at linking (Jamie approved after the minute, a list that
  did not come), or lost since (Jamie left and joined again, and its new
  record carries none), is put back at the next connection. Hive and the
  boxes are asked (each at most once a minute) only when the account owns
  a tribe Jamie can be in.
- **An older tribes server** knows no `ShowSenders` and answers nothing;
  nor does one whose broker takes no commands, or one asked about someone
  not in the tribe. After 15 seconds at linking, 3 in a sweep
  (`Engine.sweepPatience`), that is `sendersNotShown`: the Jamie row says
  "This tribe's server can't tell Jamie who is speaking yet, so everyone
  here asks with your access." The link stands, and the next connection
  asks again. The command goes under the tribe's change lock and its
  answer is waited for outside it, so an edit of the tribe meanwhile is
  not refused.
- **The row.** Once Jamie is in, the owner's Jamie row says "Jamie knows
  who is speaking here" in its line when the list says so, and why not
  when a mark failed (`AppModel.jamieMarkNotes`). Only the owner sees the
  row: a member's Peel cannot read the list (the server gives it to the
  owner alone), so it shows nothing of the mark, nor do the official apps.
- **Types 35–38.** An upgraded tribes server sends its signed record (35)
  on a join and on every change, and a marked member `SentBy` (38); 36 and
  37 are commands and answers as onions. Each is stored as every type is,
  so the read marker (`Engine.markRead`, the highest stored index) and
  `isBehind` reach past it: the server's marker is what the official apps
  and the mixer's push count read, and one left behind a record would
  count the tribe unread there. The type lists keep them out of every
  reader: no line (`shownInChats`), no unread or notification
  (`unreadTypes`), no preview, search or mention (`content`). Peel reads
  none of them yet (the record and link v3 are the sovereign tribes work).

**Deliverables.** Jamie's replies carry `metadata` with
`{ "strut": { workspace, artifacts } }`.
- `Message.strutArtifacts` (`ControlEnvelope.swift`) reads it, and each
  entry is resolved as the call chat resolves Jamie's
  (`AgentArtifact(strutEntry:workspace:)`).
- `ChatRow.rows` puts them on a tribe member's message row
  (`agentArtifacts`). This is a new, narrow rule beside "control lines are
  never shown in a tribe" (`isControlLine`): only deliverables, never your
  own messages, a DM's, or the tool rows beside them.
- Any member can forge the field, so:
  - an entry opens only on one of the viewer's own live orgs, with their
    own token. On the Mac that is `Stadeum.opensFromTribe`; on the iPhone
    `Stadeum.opening` already holds to it. Anything else shows its title
    and "@acme isn't connected here";
  - an app opens only after a confirm that names the app and version its
    link opens, never the title its sender wrote ("Open the app “board” v3
    from Acme? Anyone in the tribe could have sent this link.");
  - an https link opens as any link in a message does.

## From a box

Strut's `plans/jamie-in-tribes.md` §4 and §5.4 (item 7), specs/API.md
§13.4 and §13.6, "Places". A self-hosted box (a strut Peel is linked to,
`docs/box-link.md`) has a Jamie of its own: the box's Sphinx daemon, a
**host** of its strut. Strut keeps the tribes its people add as **places**;
the daemon follows that list, joins each tribe, and answers `@jamie` there
as the person who added it (or as the person asking, once the tribe tells
Jamie who is speaking and the box knows their Sphinx account). No Hive.

**The row** is the same row, with a second source beside Stadeum. Each box
Peel is linked to is an option in **Answers from**, named by its host,
when its strut has a Sphinx host ready. "Add Jamie from …" and "Knows who
is speaking" work the same.

**Strut**, with the person token Peel holds for the box (`BoxLink.token`,
`Authorization: Bearer`):

| Route | Answer |
|---|---|
| `GET /people/places` | `{ hosts: [{ host, account }], places: Place[] }` |
| `POST /people/places` with `{ host: "sphinx", key, link, name? }` | `{ place, account }` |
| `DELETE /people/places/sphinx/<key>` | `{ removed }` |

`key` is the tribe's pubkey, `link` its link (`Tribe.link`), `name` its name
as one line of at most 80 characters. A `hosts` entry for `sphinx` is the
box's Jamie, its `account` (`sphinx:<66 hex>`) Jamie's key; none means the
box isn't ready for tribes, and it is not offered. `places` are the
person's own, and a tribe there is answered from that box.

What Peel says when the box refuses:

| The box answers | Peel says |
|---|---|
| 409 `place_linked:` | "Someone else on <host> already added Jamie to this tribe." |
| 404 `no_host:` | "<host> isn't ready for tribes yet." |
| 404 to `GET` (a strut from before places) | nothing: the box offers no Jamie |
| 429 | "<host> is busy. Try again in a minute." |
| 401 | the token is renewed once and the call made again (`Boxes.asMember`, as Open does); a box that no longer links the key is let go |
| anything else | "<host> said: <strut's error>." |

**Peel.**
- `BoxClient.places`, `addPlace`, `removePlace` (`Sources/PeelCore/BoxPlaces.swift`)
  make the calls. A 401 is `BoxClient.TokenRefused`.
- `Boxes` (`Sources/PeelUI/Boxes.swift`) keeps what each box last said
  (`places`, never on disk), read when a tribe's details open and when a
  member request needs it (`readPlaces`), and adds and removes
  (`addJamie`, `removeJamie`). A read answered after a change made here
  does not overwrite it, as with Hive. A box forgotten or let go takes its
  places with it.
- `JamieChoices` (PeelCore) puts the row together from Stadeum's side
  (`Stadeum.jamieOrgs`, while it is connected) and the boxes:
  - `options`: the orgs as today, then each box with a Jamie ready, then
    No Jamie. A box's id is `box:<its address>` (`JamieSource`), which no
    peer id can be.
  - `pick`: known once every source has said (Hive, while connected, and
    each box). A tribe that is a place on a box is answered from it.
    Hive's read failing keeps the row waiting, with its words and Try
    again, as today. A box whose read failed (and had nothing read before)
    is left out (`failed`), and the row says why under it: one box that is
    down never takes the orgs away. Its Jamie may still be in a tribe the
    row then shows as No Jamie, until the box answers.
  - `plan`: a pick adds the new source first, so a refusal (409, 404)
    leaves the old one answering; then every other source that has Jamie
    in the tribe is removed. Between two orgs it is still Hive's one link.
    An old one that would not go is said ("Could not remove Jamie from
    Acme."), and the row says Jamie is there from both until a pick fixes
    it (`AppModel.jamieTwice`).
  - `suggestion`: today's org first; with none, a box whose host is the
    host of the tribe's app or second brain.
- `AppModel.setJamie(_:for:)` follows the plan, marks the new Jamie by its
  own key (`markJamie(_:in:)`) and unmarks the one that left.
  `jamieSeesSenders` and the row's line read the picked Jamie's key:
  Hive's, or the box's. Every connection marks a box's Jamie where it is
  not, as it does Hive's ("Never a setting", above).
- **Approving.** A member request in a tribe the person owns approves, by
  key and once a session, Hive's Jamie as before, and a box's Jamie only
  where the person added the tribe on that box from this device this
  session (`Boxes.jamiesAdded`, with the key the box answered then). A
  box's own list is its database: a box Peel is merely linked to (to open
  its apps) could name any tribe of the owner's, and any key as its Jamie,
  and have that key let into a private tribe unasked. Jamie asks to join a
  few seconds after the tap, so the device that tapped approves it. One
  added on the other device, or before a restart, waits in Members. The
  `othersJamie` warning is still Hive's alone.
- **Stadeum off.** The row offers the boxes and leaves Connect Stadeum out
  only while a box offers a Jamie (or has not said yet,
  `JamieChoices.offersBoxes`). With none, it offers Connect Stadeum as
  before.

**Deliverables.** Strut's `plans/tribe-cards-from-a-box.md` (stakwork/strut#965),
item 3: Peel's side built 2026-11-30, Mac and iPhone. It needs a daemon that
names the box on its replies (item 2, stakwork/sphinx) and a strut that
gives the daemon its address (item 1, `base` on `PUT /hosts/me`); without
them a reply carries no `box` and shows its text, as before.
- A box's Jamie's reply carries `{ "strut": { box, conversation, run,
  artifacts } }`: `box` is strut's `STRUT_PUBLIC_URL` with no `/` at its end,
  the address Peel keeps as `BoxLink.url`. A post names `workspace` (Hive)
  or `box`, never both; with `workspace` Peel reads it as Hive's.
- `CallChatWire.artifacts` reads `box` where there is no `workspace`, in a
  tribe's post only (`Message.strutEntries`; a call's chat reads no box), as
  a box's link is read (`Seller.base`: https, or http to this machine;
  host in lower case, no default port, no `/` at the end), and
  `AgentArtifact(strutEntry:box:)` each entry. Its handle is
  `.box(<address>, <what the box's UI shows>)`, and nothing else is a card
  that opens:

  | Entry | Opened on the box as |
  |---|---|
  | `app { name, version? }`, or a `url` that is an app's document | `?app=<name>[@<version>]` |
  | `url` `/jobs/<job>/files/…` or `/artifacts/<run>/…` | `?artifact=<url>` |
  | `peer`, `via?`, `job`, `path` (every hop a peer id) | `?artifact=/peers/<peer>[/peers/<via>]/jobs/<job>/files/<path>` |
  | an absolute https `url` | the link, as any link in a message |
  | anything else (`//`, `..`, another route, `/peers/…` as a `url`, an app name strut refuses, a peer's app) | its title only |

- It opens only on the box linked here at the post's address, both read
  the same way (`AgentArtifact.Handle.link(in:)` over `Boxes.links`): any
  member can forge `metadata`, and a box at any other address is never
  sent a token; the token goes only to the kept link's own address.
  `Boxes.page(showing:title:)` checks the token as Open does (`home(of:)`:
  a 401 is renewed once) and gives an `OrgPageRequest` at
  `StrutUI.page(on: <box>, "artifact" | "app", …)` (`OrgPageRequest.showing`),
  the token as the first
  request's bearer and in the page's storage, never in its address. The Mac
  shows it in the web pane (`AppModel.openOnBox`, `WebPane.open(box:)`), the
  iPhone in `OrgPageSheet`. It ends when the box goes, as Open's page does,
  and one whose box is forgotten while its token is checked never opens.
- An app sent in a tribe asks first, naming the app and the box ("Open the
  app “acme/board” v3 from acme? Anyone in the tribe could have sent this
  link."). A box's handle has no `app` of its own (`Handle.app` is nil;
  the box's is `shown.app`), so nothing that opens on Peel's own strut or
  an org's takes it for one of theirs.
- A box not linked here: the title and "strut.acme.com isn't linked here"
  (`Handle.notLinked`), or the entry's https link if it has one.
- Any reader linked to the box opens the card, not only the person the turn
  ran as: a person token reads every GET on its box.
- A card whose box refuses even a renewed token says why where Open does
  (Stadeum servers), not in the chat.

**Proposals.** [box-proposals.md](box-proposals.md), work item 3: Peel's
side built 2026-11-30, Mac and iPhone (one PR, D4). It needs the daemon's
post to name its box and carry Hive's stub (item 2, stakwork/sphinx), and
for an outcome after a decision made outside the tribe, a strut that lets a
host read its own conversations' proposals (item 1). Without them a post
reads as none of a box's and shows its text, as before.
- The post carries `{ "strut": { box, conversation, proposals: [{ id,
  step, title, status, url }] } }`. `StrutProposals` reads `box` where
  there is no `workspace`, with `Seller.base` as a deliverable's, and the
  post's `conversation`, which must be a host's own (`host/<host>/…`,
  `ProposalRecord.isHostConversation`); a post with neither reads as none
  (today's daemon's `{ conversation, proposals: [{ id, title }] }` too).
  The entries are read as Hive's stub alone: the post's own `by`,
  `approver`, `card`, `input`, `summary` and `rationale` are dropped, so its
  card is always the box's record. Posts stored before this build are read
  again as the watch opens (`proposalPostsVersion` "4"). The source is `ProposalSource.box(<address>)`, kept as
  `box:<address>`; the post's conversation is kept with it
  (`TribePost.conversation`, the `proposal` table's v41 column).
- **Filled** at Hive's three moments (`ProposalWatch.fillCard`: the post
  taken up, the card opened, an outcome), never on a timer, with `GET
  <kept BoxLink.url>/proposals/:id` as the member (`Boxes.proposals(on:)`,
  `asMember`: a 401 renewed once), never the post's string. strut's record
  is the card only when its `by.conversation` is the post's
  (`TribePost.carries`), so a post naming the person's own Jamie app
  proposal never draws it. A 404, a 403, another conversation's record or
  no answer leave the post's title; a silent box is tried a few times,
  longer apart.
- **Not linked here:** the title and "<host> isn't linked here"
  (`BoxLink.notLinked`, the deliverables' line). Nothing is requested.
- **Whose buttons** (`KeptProposal.boxDecider`): the reader whose
  `BoxLink.actor` there is the record's `by.actor`. No owner fallback:
  everyone else sees the card and its badge with no line under it
  (`TribeDecider.notHere`), the post's text says who decides.
- **Deciding** (`ProposalWatch.decide`, which `answerInTribe` takes a
  box's card to, D1): `POST <box>/proposals/:id/decide { action }` as the
  member, in every tribe, never a reply; and only for the reader the
  record names. The answer: 200 is the record after (`KeptProposal.take(read:)`,
  never behind the posts); 409 the record as it stands; 403
  `admin_required:` "Only an admin of <name> can accept this.", any other
  403 "You can't decide this one here."; 400 "<name> refused: <strut's
  words>"; 404 "<name> no longer has this proposal."; no answer "<name>
  could not be reached, so nothing was decided. Try again in a moment."
  `<name>` is the box's short name (`BoxLink.title`).
- **Only an admin accepts it** (`approver: "admin"`, D5): Reject alone, and
  "Only an admin of <name> can accept this." (`ProposalWatch.onlyAdminAccepts`),
  with no accept sent, unless the box last said the person is an admin there
  (`viewer.admin` on its reads, strut#1362: Peel's link made as an admin's).
  Then Accept, and it goes; a `403 admin_required:` (demoted since) puts
  Reject alone back. Such a card, still pending, is read again each time
  its decider opens it. The same on a box's card at the end of the agent chat, which
  Peel decides with the person's token too.
- **The outcome** Jamie posts in the post's thread (`{ box, conversation,
  proposals: [{ id, step, title, status, error? }] }`) ends the card for
  everyone, from the post's poster only, as Hive's.
- **On the Mac**, each linked box's `GET /proposals?status=pending` (the
  person's own threads there: the Jamie app, a hand-off from Peel's agent)
  joins the workspaces' at the end of the agent chat under its short name,
  decided there (D6). A post never takes a card the list gave.
- **On the iPhone** the watch opens too, for a tribe's cards alone (no
  lists, no `readLocal`, `ProposalWatch.listsPending`). Its card under the
  post (`TribeProposalCards`, Apps/iOS) shows the title, where it is from
  and how it stands; a tap opens it in a sheet with the facts and, for the
  one who decides it, the card's own buttons. Hive's tribe cards come with
  it (D7), answered by a reply as on the Mac.

**Not built.**
- A box's Jamie in a tribe for someone else's place (another person on that
  box added the owner's tribe), or added on the other device, is not
  approved unasked, and nothing says why: its request waits in Members.
- With Stadeum off, a tribe Hive still links is not seen: picking a box
  then leaves Hive's Jamie in too (strut's plan, §11: remove the central
  one first).
- A box that no longer links the key (its renewal's `403 not_linked`) is
  let go, as Open does; a read of places in the background can do that
  too. One that refuses even a renewed token is said and kept (2026-11-30,
  docs/box-talk.md: a forwarded voice service's 401 is not an unlink).
- Peel's list of places is the person's own on each box; the Jamie app on
  the box does not list them yet (strut's plan, §11). Forgetting a box in
  Peel is local, as its link is: its Jamie stays in the tribes added there
  until they are removed first (No Jamie), or the link is removed in
  Connect on the box, which takes its places with it.

## One Jamie

Reported on 2026-12-07 (cabal.stadeum.ai): a tribe whose Jamie was moved
from the box to a Hive org and back read **Jamie_2**. Which member held
the plain name there was not looked at; what follows is from the code.

**Why.** The tribes server keeps members' names apart: when a member
posts under a name another member's record already has, it forwards the
post as `name_2` and keeps that as the member's name
(`tribes/src/forward.rs`, `uniqueify_alias`), until that member posts
again with the name free. Every Jamie joins as "Jamie", and each one
answers `@jamie` with or without the `_2`. So a tribe reads `Jamie_2` for
as long as a second member named Jamie is on its list, and both answer.
A second one stays when:

- a move adds the new Jamie before the old one leaves (`setJamie`, so a
  refusal leaves the old one answering). That one clears by itself: the
  old one leaves, and the new one's next post is "Jamie" again;
- the old one's leave never reached the tribe. Its service counts a
  leave sent as done after ten seconds, drops one that failed three
  times, and before stakwork/sphinx#420 (tribes server v0.6.34) a leave
  removed no one. Nothing sends it again;
- its source is gone from Peel: Hive's Jamie, once Peel stopped pairing
  with Hive; a box forgotten here; a box whose Jamie got a new key (its
  old key is still a member, and nothing speaks for it);
- someone else's box has the tribe as a place too.

Only the owner removing the member clears those.

**The rule** (`TribeMembers.otherJamies(besides:owner:)`, PeelCore). On
the owner's member list, beside the Jamies the person has in the tribe
from the boxes linked on this device, another Jamie is a confirmed member
that is either:

- **named as one of the person's Jamies**, with or without the `_2`. This
  is the case reported: Peel takes the mark off a Jamie when it takes it
  out (`setJamie`, `stopShowingSenders`), so one whose leave never reached
  the tribe is an unmarked member that holds Jamie's name. It may also be
  a person who chose the name;
- **marked** to know who is speaking (`seesSenders`). Peel marks the
  Jamies it puts in, so a marked member that is none of the person's is
  usually one never taken out, whose server is no longer linked here:
  Hive's, after an upgrade. The mark is no proof: it is put on whatever
  key a linked box says is its Jamie's (`markLinkedJamies`), and any
  owner's tool can set it.

Never the owner, never one waiting to join (its request is answered in
Members). Peel says none unless it knows where every Jamie of the
person's is (`JamieChoices.otherJamies`, `AppModel.otherJamies(in:)`):
the kept links read; each linked box's last read answered, by the box
itself (a 404 is a strut with no places, or a proxy: `BoxPlaces.answered`);
and each box that has the tribe saying its Jamie's key. One the person
took out on this device within the last minute is leaving, not another
(`JamieApprovals.isLeaving`).

**What Peel does.**

- **The row lists each one**, under "Answers from" on the Mac and the
  iPhone: a line of what is so (`TribeJamiePicker.othersNote`), then each
  other Jamie by its name as the tribe lists it and the ends of its key
  (`line(of:)`), with a **Remove** that names it and asks first, as
  Members' does (`TribeJamiePicker.remove`, `AppModel.removeOtherJamie`).
  The line: of a marked one "Another Jamie is in this tribe too, and each
  answers."; with no Jamie picked (and with no box linked at all) "Jamie
  is in this tribe from a server not linked here.", said as a fact since
  it may be one the person added on their other device; of ones that only
  share the name "Two members here share the name Jamie, so one shows as
  Jamie_2.", which calls no one a Jamie and says nothing of which to remove.
- **The removal** reads what the boxes and the tribe say again, and takes
  out that one member, only while it still is another Jamie.
- **Each connection says a marked one once a session** above the tribe's
  composer (`markLinkedJamies`, `sayOtherJamies`), from the lists the
  sweep reads anyway, with where its Remove is. Never one that only
  shares the name: a person named Jamie stays, and would be said forever.

**Decided.**

- **Never removed unasked** (the independent reviews, 2026-12-07; the
  first draft removed marked ones on a pick). A removal costs the tribe's
  price, cannot be taken back, and neither the mark nor the name proves a
  member is a leftover. So the owner removes each by name, with a confirm.
  A pick adds and removes only at the boxes it names.
- **Removed, not asked to leave.** Peel has no way to ask a source it is
  not linked to, and Hive is not asked: the removal reaches the Jamie,
  whose service then lets go of the tribe by itself (a box drops the
  place, Hive the link).
- **Once.** The tribes server lowers the member count for a removal
  whether or not the member is there. So only a member on the list Peel
  holds is removed, and one removed is leaving for a minute, as one its
  box was told to take out is: neither listed nor removed again. Past the
  minute it is listed again.
- **The name follows.** The Jamie that stays reads "Jamie" from its next
  post; what it posted as `Jamie_2` keeps that name.

**Not built.**

- Peel does not ask a box's Jamie to post, so the name on the member list
  stays `Jamie_2` until someone asks it something.
- A tribe whose only Jamie is one left behind, unmarked (taken out, its
  leave lost, and no Jamie of the person's there since): nothing tells it
  from a person, so nothing is said. It is in Members.
- A tribe linked to a Hive org that no box has as a place is not read at
  a connection (the sweep reads the tribes the boxes have): Hive's Jamie
  there is said only in the tribe's details.
- A linked box is believed about its Jamie's key (it is marked on the
  box's word, as before this), so a box that lies can have a member
  listed here as another Jamie. The owner still removes by name.

Tests: `BoxPlacesTests` (which members are another Jamie; nothing said
until every linked box has itself answered), `JamieRowTests` (the row's
line, and each one's own), `JamieLeavingTests` (the minute). The removal
itself is the owner's `kickMember`, the path Members uses. Nothing here
was run against a tribes server or in the running app: who is listed and
removed in a live tribe is not checked.

## Proposals in a tribe

Status: Peel's side built 2026-10-31 (PR #464, with the proposal cards of
the agent chat). It waits for Hive's half: the proposal in Jamie's post
and the decision from the owner's reply (its PR number goes here once it
is open). Checked against stand-in posts on the local stack, not a Hive.
The stub (strut's `plans/proposal-links.md`, stakwork/strut#406): Peel's
side built 2026-11-01; a member's read of another person's proposal needs
strut#407 on the org's swarm. From a box's Jamie: decided, not built; the
card is answered on the box with the person's token rather than by a reply
([box-proposals.md](box-proposals.md)).

A `@jamie` turn in a tribe runs as the person who asked when the tribe
told Jamie and Stadeum knows them, else as the owner ("Who is asking"), so
what it proposes (a `package/install`, an `app/grant`, a delete: strut's
proposals, docs/agent-on-strut.md, "Built: proposal cards") is that
person's to decide. They decide it in the tribe, on Jamie's post, and
everyone there sees the card and how it ended.

**The carrier.** Hive's post "Waiting for <owner> to approve: <title>"
names each proposal in `metadata.strut`, beside the deliverables, as a
stub: a reference, about 150 bytes, never the card (a tribe envelope
carries references only):

```
"strut": { "workspace": "<slug>", "artifacts": [ … ],
           "proposals": [ { "id", "step", "title", "status", "url": "/proposals/<id>" } ] }
```

A Hive from before the stub sends the whole brief instead: `summary`,
`card` (strut's card exactly as in #464, `{ v: 1, title, summary?, fields,
actions, full }`), `rationale` and `createdAt` beside the stub's keys;
such a post is drawn as it came and never read (below). A swarm whose
strut is older than `c23756a` sends no card, and the card is built from
the title and the summary (`ProposalCard.generic`). `url` is
strut-relative and marks a proposal the post made, against a reply's
outcome, which has none. Unknown keys are ignored, as are entries Peel
cannot read; up to ten per post (`StrutProposals.most`).
`Message.strutProposals` reads it (`StrutProposals`, PeelCore
`Proposal.swift`); `ChatRow.rows` puts it on a member's row in a tribe,
beside the deliverables, never on your own, and on the row that stands for
the post once replies fold it into its thread (the owner's own answer is
such a reply: the card must not fold away with it; `takeStrutEntries`).

**The card.** `TribeProposalCards` (Mac, `ProposalCardViews.swift`) draws
each as `ProposalCardView` under the post, shut to its title, the
workspace and step, and its badge until a click on the title opens the
rest, as in the agent chat: the summary, the fields (a `danger` one tinted
as a loss), the model's reason apart, "Not everything is shown" when the
fields do not cover the input. A stub's card, read from the org's strut
(below), has the input, so "Show the full input" opens it; a post from an
older Hive carries the card and never the input, so a field strut cut ends
in "…" (`Field.shownValue`, not strut's "(see full input)", which is no
link) and the line says the rest wasn't sent; shut, the card takes no key.
Whose buttons they are is `TribeDecider`'s (`ProposalWatch.tribeDecider`,
PeelCore `Storage+Proposals.swift`): strut's record, once read, names the
person the turn ran as (`by.actor`), and the viewer whose Stadeum actor
(`HiveLink.actor`) it is gets the card's own two buttons, and Return and
Escape as in the agent chat, the owner or not. With no record of strut's
read (a stub not read yet, or one strut would not show; a post that carried
its card), the tribe's owner gets them (`Tribe.canManage`, the list's
`isOwner`), as before. Everyone else sees the card, its badge, and whose
it is: "tom's to decide." (the actor's GitHub login, the part of Hive's
`<login>-<id>` before the id), "The person who asked decides this." for an
actor with no login, or "The tribe's owner decides this." with no record
read. So the owner gets no buttons on a card strut says is a member's: Hive
would answer their reply "<name>'s to decide." Not on the iPhone yet, as
#464 left it.

**Reading the card.** A stub's card (`ProposalRecord.isStub`: no card, no
input) is the org's strut's record, read with the person's own token for
that workspace, `GET /proposals/:id` through `HivePeer.proposal`:
strut#407 lets a person token read any proposal on its strut by id (the
lists stay the person's own, and deciding stays the proposer's), so any
member paired with the org reads it, the owner and everyone else alike.
`ProposalWatch.fillCard` reads it only when this Peel holds a Stadeum
pairing for the envelope's `workspace`, and only at three moments: the
post is taken up (live, from history, or as the watch opens; a copy of it
coming round again reads only what strut has not answered here); the card
is opened while it is still the stub (`ProposalWatch.opened`, from the
title's click); and Jamie's outcome reply for it arrives, for the decision
and the result. Never on a timer. strut's record fills the card (fields,
words, input, reason, who proposed it) and its status wins, but a read
never takes a card back behind the posts, from running to pending or from
over to open (`KeptProposal.take(read:)`); the card stays under its post,
on the posts' clock, and the tribe's outcome posts still move it
(`KeptProposal.cardFromStrut` marks a card that came as a stub; a post's
own `by`, which any member could write, is never read, so a post's card is
never taken for strut's). In a tribe a 404 or a 403 from that read means
"not readable here", never gone or not yours: the card stays the post's
title, open, the owner's buttons still there, and says "This card opens
for members of <org>." (`ProposalWatch.tribeNote`). A member who is not
paired with the org (or paired with another one only) reads nothing and
sees the same: the title from the post, its badge, and that line, which is
all the post's text says anyway. A read that does not answer is tried
again a few times, longer apart, then left until the next moment; it never
ends the card. A post that carries a card is drawn as it came and never
read.

**Deciding.** The click sends a plain reply in the tribe to Jamie's post
(`Engine.sendText(_:to:replyTo:)`, `ProposalWatch.answerInTribe` through
`sendReply`, installed by `AppModel`) whose text is the card's own word
(`actions.accept` or `actions.reject`, else Accept and Reject). Nothing
else goes with it: the daemon forwards a reply to a Jamie post with its
`replyTo`, `owner` and, from a tribes server that names senders, `sender`,
and Hive matches the text against the card's words and decides on the
org's strut as the person the turn ran as, when the reply is theirs. The
reply itself, arriving like any message of yours (sent here, or from your
other device), is the answer (`ProposalWatch.answered(byOwn:)`: a reply of
yours in the post's thread whose text is a card's own word; kept as
`KeptProposal.answeredAt` and `answer`, so a restart shows it still): the
card shows Accepting… or Rejecting…, the buttons gone, on every device of
yours. Peel never decides a tribe's proposal with the person token, though
the person holds one: one path, through Hive, so the outcome is in the
tribe for everyone. After ten minutes with no word
from Jamie (`KeptProposal.answerPatience`) the card says "No answer yet:
the reply may not have reached Jamie" and offers the buttons again; a
second answer is another reply.

**The outcome.** Hive replies under the same post with a readable line
("Applied: <title>", "Rejected: <title>", "Failed: <title> — <error>")
carrying `metadata.strut.proposals: [{ id, status, title, step, error? }]`,
no card. Peel takes it only from the same member (by alias, which the
tribes server keeps unique in a tribe) in the thread of the post whose
card it is (the mention's, which Jamie's post and its outcome both reply
to; `TribePost.thread`, v31) (any member can write the field, as with a deliverable): the
card moves to Applied, Rejected or Failed with the error. The posts may
come in any order (history pages do): the later post has the last word
on the status, so a copy of the carrier coming round again never reopens
a decided card, and an outcome that comes before its post is kept as
ended on the post its reply answers (`KeptProposal.take`). A reply with
no proposals in its metadata is a normal turn, nothing for the card.

**Kept.** Each is kept per (workspace, id) in the `proposal` table of #464
with its post (`tribe`, `post`, `poster`) and the answer, so a restart
redraws it; a tribe's is never forgotten with a workspace's old ones (its
card stays on its post). Where a proposal's truth comes from is one rule,
`KeptProposal.fromStrut`: strut's record, read with the person's token,
for Peel's own strut's and a workspace's; the tribe's posts for one on a
post, with its card (and, at its moments, its status) from strut's record
when the post sent a stub. So the owner's `ProposalWatch`, which lists the
same proposal on the org's strut by person token, never shows one on a
post at the end of the agent chat too, never reads it on a timer, and
leaves it alone in the list once it is on a post (a list read just before
a decision must not reopen a card its outcome ended, nor put the Mac's
clock where the posts' dates go: a record listed first takes the posts'
clock from its post on). Posts that came while nothing watched (before
this build, or to the CLI on the profile) are taken up as the watch opens,
from where its last look got to (`Storage.proposalPosts(after:)`,
`Setting.proposalPostsScan`), so a later open reads nothing twice. The
look reads only the tribes' rows, so its posts are taken up without asking
which chats are tribes: the watch opens before the account has listed
them. A new `Storage.proposalPostsVersion` reads every row again once;
version 2 does, because the first watch asked, was told none, and took
none of the posts.

**Tests.** `ProposalTests` (a post's proposals and a reply's outcomes
read, what is skipped, the posts in any order, the stale answer, the
store, a stub's card taken from strut's record, never behind the posts,
and a post's `by` never read), `ProposalWatchTests` (kept from the post,
never a workspace's card, the owner's reply with the card's word, ended by
Jamie's word in the thread and by no one else's, a reply that could not
go, a reopen; a stub read when taken up and when Jamie's word comes and at
no other time, a 404 or 403 leaving the title and the line rather than
gone (and a copy of the post not asking again), a silent strut never given
up on, no read with no pairing or for a post that carries a card), the
journey `Journeys/Tribes/aProposalOnJamiesPostIsAnsweredByTheOwnersReply`
(through the real core: Bob posts as Jamie with the metadata, Alice's
answer reaches him as a reply to his post with the card's word, his
outcome ends her card, Carol gets the post too), and the offscreen check
in `docs/testing.md`, "Proposal cards in a tribe".

## Choices the plan left open

1. **Preselected.** The plan says the pick is preselected from the tribe's
   `app_url` or `second_brain_url`, as calls are. For a call that is only
   a default. Here a checked org would mean Jamie is in the tribe when it
   is not. So the check is always Hive's link, and the org the tribe's
   pages point to is the one-tap **Add Jamie from …** button.
2. **When links are read.** Not at every unlock: on opening a tribe's
   details, and when a member request needs them.
3. **Both devices may approve.** If the Mac and the iPhone are both open,
   each may send the approval. The second one costs the tribe's price.
   Within one device it goes once a session. The engine names the request
   by the newest one with Jamie's alias (`answerJoinRequest(.member…)`), so
   someone asking just after Jamie under the same alias gets their card
   marked as answered while Jamie's stays open.
4. **The tribe's name** goes to Hive as `tribe.name`, nothing when the
   tribe has none.
5. **A deleted or left tribe** shows no Jamie row (`canManage`), and
   neither does a tribe whose tribes server Peel does not know (no host for
   Jamie to join through).
6. **The text keeps its links.** Hive's post names each deliverable as
   `Title: url` in the text, which everyone sees. Peel leaves the text as
   it is and adds its lines under it, so a member who is not paired with
   the org still has Hive's link.

## Tests

- `BoxPlacesTests` (PeelCore): a box's places read, added and removed as
  the person on a stand-in, the box's Jamie and the person's tribes taken
  from strut's answer, its refusals in words, a 401 as `TokenRefused`; the
  row's choices (`JamieChoices`): the pick waiting for every source, the
  options, what a pick adds and removes, the suggestion.
- `BoxesTests` (PeelUI): a box's places read, added and removed as its
  member, a refused token renewed once, a failed read keeping what was
  read, a forgotten box taking its places with it.
- `HiveTests`: linking, listing and unlinking with the device credential,
  the request shapes, and Hive's refusals in words; the Sphinx key told to
  Hive and each of its answers, the renewal's `sphinx`, and the proof as a
  vector Hive's own `verifySphinxToken` takes.
- `StadeumTests`: the links as Hive keeps them, the pick and the options,
  the minute's cache, a read answered after a link not taking it back, and
  that a tribe's deliverable opens only on a paired org; the Sphinx key
  told after a pairing, once a launch and after a renewal while Stadeum
  does not know it, a 404 asked again, a 409 said once and never asked
  again for that key, nothing once a renewal says Stadeum knows it; an
  unlink Hive refuses keeping the link, only a taken one naming Jamie.
  `JamieSweepTests` (same file): the sweep before the connection doing
  nothing and asking nobody, the connection marking; the Jamies it marks,
  Hive's and each box's, none for a box with no Sphinx host.
- `TribeSendersTests` (in `TribeTests.swift`, against a stand-in tribes
  server on the transport, `TribesServer` in PeelTestSupport): Jamie
  marked once listed in, public (absent first) or private (pending first),
  and not before; a list that does not come asked for again until the
  tries run out; the lists with and without `sees_senders`; every sweep
  reading the list, marked already sending no command, a mark lost since
  (Jamie joined again) put back, a tribe not owned left alone, an unlink
  sending it off; a server from before the command leaving it unmarked,
  `sendersNotShown`, and the next sweep asking again; an edit while the
  mark waits not refused; an answer to a request that could not be sent
  not kept as on its way, and the next try not refused as answered.
- `JamieLeavingTests` (in `StadeumTests.swift`): Hive's Jamie in a tribe
  with no link not someone else's for a minute after the person took it
  out, in whatever case the keys are spelled; one asking to join, one
  still in after the minute, one in another tribe and a clock set back
  all still someone else's.
- `AuditSecretsTests`: no memes challenge under 8 bytes (a Hive token's 4)
  signed, the real server's and the stub's signed as before.
- `SenderTests`: types 35 and 38 stored, live or from history, yet no line,
  no unread and no preview, the texts beside them all three; the read
  marker reaching past the record.
- `ProposalWatchTests`: whose a tribe's card is, by strut's record (the
  member's own, the linker's, an actor with no login) or with none read
  the owner's, and the line everyone else reads.
- `ControlRowTests`: a tribe member's deliverables on their row, never
  yours or a DM's; an app's confirm names what it opens.
- `EngineFailureTests`: `approveWaitingMember`'s refusals.

## Not checked

- In the running app, on either device, against a Hive with the routes on.
- The approval against a real tribes server. Its refusals are tested;
  approving a waiting member by key is the same `answerJoinRequest` path
  the Members panel uses.
- An answer that went out kept under its request, and the row saying
  "Approving…" for it: a send needs the tribe in the core, which the
  offline tests do not have, and no journey approves a request. The
  model's part (`joinAnswers`, `setJamie` keeping a Jamie as leaving,
  `checkJamie` looking again) has no test of its own; the row was not
  clicked in the running app, and the iPhone's was not compiled (no
  iPhone slices of the core for this lock here).
- Who is asking, live: a tribe on a tribes server with sphinx#419 and a
  Hive with #5688, a member paired with the org asking `@jamie` as
  themself and answering their own card, another member refused; the mark
  at linking and at the next connection; an older tribes server's line.
  `AppModel`'s part (`setJamie`, `markJamie`, `markLinkedJamies`,
  `Stadeum.opened`) has no test of its own; the engine, the sweep and the
  Stadeum parts it calls do.
- The iPhone's Jamie row and You › Stadeum line were not compiled here (the
  iOS slices of the core were not built). Since "From a box" both apps
  build, the iPhone's for the simulator.
- From a box, live: a box running strut with #787 and the daemon of
  stakwork/sphinx#440 joining a tribe Peel added, its private join approved,
  its `@jamie` answered, and the mark.
