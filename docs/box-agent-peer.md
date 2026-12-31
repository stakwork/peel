# Peel's agent asks a Stadeum server's Jamie

> **Hive is gone from Peel (2026-12-07).** Peel no longer pairs with Hive,
> calls through it or links tribes through it; it links only to Stadeum
> servers, through their Jamie app ([box-link.md](box-link.md)). Where this
> file describes Hive (its pairing, its workspaces as peers, call tickets,
> tribe links), that is the record of what was built: none of it is in
> Peel.

Status (2026-11-30): **decided; all four items built.** Item 1 (Mac and
iPhone) is stakwork/peel#645, item 2 (runner) stakwork/sphinx#450 and
item 4 (Android) stakwork/peel-android#161, all merged; item 3 (runner's
rooms on the servers) is `feature/runner-server-rooms` ("Built: item 3"
below). Evan took the defaults for D2–D6 and the short name for D1 (in
bold at the end); the plan is written with them.

## Why

Evan wants Jamie on his own Stadeum server (peel.stakwork.ai) to drive
work, on that server and through it on others, rather than a Claude Code
session with pasted keys. From Peel that means: in the agent's DM, `＠peel`
hands the turn to that server's Jamie, as `＠stakwork` hands it to a Hive
workspace's assistant today.

It doesn't work today. `＠<workspace>` reaches a workspace because
`AutomationsClient.syncPeers` (`Sources/PeelAgent/Hive.swift`) puts each
`Stadeum.live` org on Peel's own strut as a peer, and the orchestrator
calls it with `strut/run-workflow` behind the Mac's card (`PeerRequest`,
docs/connectors-and-authoring.md §6). A linked server (`BoxLink`,
docs/box-link.md) is no peer there, and `syncPeers` takes off any peer that
is not Hive's. So Peel's agent cannot reach a server's Jamie at all.

## The plan in one line

Peel puts each linked server on its own strut as a peer, with the person
token it already keeps and renews for it, beside the workspaces and never
in `Stadeum.live`. From there the turn, the card, the reply and the
deliverables take the path a workspace's already take.

## What goes on Peel's strut

One record per linked server, `PUT /peers/:id`, beside the workspaces' in
the same `syncPeers` call (it makes strut's peers exactly what it is given,
so both lists always go together):

| Field | Value | Example |
|---|---|---|
| `id` | `BoxLink.title`, its short name (D1) | `peel` |
| `baseUrl` | `BoxLink.url`, its mount path included | `https://peel.stakwork.ai` |
| `token` | `BoxLink.token`, the member's person token | `strut-person.…` |
| `label` | The same short name, what the card and the reply call it | `peel` |
| `description` | Who the person is there, for the model (below) | `Jamie on the Stadeum server peel.stakwork.ai. The user is alice there: its session is alice/<conversation>.` |

`BoxLink` keeps nothing new: the short name comes from its address. The
record is the strut shape `HivePeer` already writes, so `syncPeers` takes
`stadeum.live + boxes.peers` and nothing about it changes but its comment.

A linked server is put on strut when all of these hold, else it is left
off (and has no `＠`):

- Peel sends it a token at all (`BoxLink.reachable`: https, or this
  machine on a development profile), the same rule as a workspace's.
- Its short name is a strut peer id (`Handle.isPeerID`) that no workspace
  and no server linked before it has. None clash today; one that did would
  wait off strut until the other goes.
- Its member's actor is a session id's first segment (strut's `idProblem`),
  since the thread there is under it (below).

When the records follow the links:

| What happens | Peel's strut |
|---|---|
| The agent's strut starts (`startBridge`, where `syncHive` runs now) | Every server put, with the workspaces |
| A server linked, or its token renewed (`Boxes.keep`, about daily) | Put again with the new token |
| Linked again as another member | Put again; its Always rule revoked (D3) |
| Forget, or let go (`403 not_linked`) | Taken off (`DELETE /peers/:id`); its Always rule revoked |
| Stadeum paired, renewed, revoked or disconnected | Servers put again beside the new workspaces; nothing of theirs revoked |
| The account closes, Peel quits | Nothing: strut stops; the next start puts them from what is kept |
| Peel Home moved | Nothing, as for workspaces: Peel puts no peers on the home server's strut |

`Boxes` gets one hook, called after a link is kept, forgotten or let go
(never on open or close), as Stadeum has `StadeumHost`. The Mac's hook runs
the one peer sync, the one `syncHive` becomes (`syncPeers(on:)`). The token
is a week long and renewed daily, so strut's copy is never more than a day
old while Peel runs; a Mac asleep for longer renews as the account opens.

## How a turn goes

1. **Ask.** In the agent's DM the person types `＠peel` (the Mac's
   picker, below) or names the server in words. The orchestrator calls
   `strut/run-workflow { peer: "peel", workflow: "orchestrator",
   input: { prompt, session: "alice/<conversation>" }, room: true }`.
2. **The card.** `strut/run-workflow` is in Peel's `orchestrator.approve`
   and `job.approve`, so the call is a proposal; runner relays it and the
   Mac draws the workspace card, worded for a server (below). Allow once,
   Always for this server, or Deny.
3. **On the server.** Peel's strut posts the run with the person token.
   The token is a person token (`peer:person`), so the server's
   `orchestrator` (`peer: person`) runs as alice: her secrets there, her
   billing, her thread. Peel's strut also sends `x-strut-actor` (the Hive
   actor, or none); the server ignores it for a person token.
4. **The reply.** Strut waits on the run and hands the answer back.
   Runner writes it to the DM as `peel: <reply>` (the record's label), the
   deliverables as Peel's handles (`metadata.peel.artifacts`), as for a
   workspace (runner's `handoff_line`, `org_artifact`). No change.
5. **Deliverables.** Each comes back tagged `{ peer: "peel", job }`. On
   the Mac it opens in the web pane through Peel's strut's read-through
   (`/peers/peel/jobs/<job>/files/…`), which uses the record's token: the
   same code as a workspace's. On the iPhone and
   Android it opens on the server itself, as the member (D5).
6. **Later.** A job the server's Jamie starts reports when it ends, on
   alice's room on the server, which runner holds once items 2 and 3 land
   (D4). Until then the person asks again for a job's result.

A job on Peel's strut can hand to a server the same way, behind the same
card, since `job.approve` lists the step too. Nothing else changes for
workspaces.

### The session on the server

A person token's run opens the actor's own threads as they are
(`<actor>`, `<actor>/…`): the member's own on the server, beside their
other conversations there. Any other id goes under `peer/<id>`, which strut keys by the id alone, not
the person: two people's Peels sending the same id there would share a
thread. So a server's call must name the member's own thread,
`<actor>/<conversation>` (D2), where the actor is the server's for the
member (`BoxLink.actor`), not Hive's.

Peel makes that hold, rather than trust the model:

- The record's description names it, in the model's words (above), and
  `strut/list-peers` shows the description to the model.
- Peel's own section (`Orchestrator.workspacesPrompt`) gets one paragraph,
  present with or without Hive (strut renders its own
  `personalOrchestratorSystem` only for a Hive actor): a Stadeum server
  the user is linked to is a peer too; ask its Jamie with the call above,
  its session under who the user is there as its description says; relay
  its answer word for word.
- **The Mac's card refuses** a call to a server whose `input.session` is
  missing or not under that member's actor, with words the agent reads:
  "Not sent: peel takes the session alice/<conversation>." A slip costs
  one retry and never reaches the server.

### The card

The workspace card (`DeviceActions.peerCall`), with two changes for a
server. `PeerRequest` gains the call's `session`, and the Mac's
`ProposalReader.peer` adds the server it names (matched by id in
`boxes.links`); `peerCall` then:

- checks the session (above), and otherwise everything it checks now (the
  message showable and short enough, nothing in the input but the message
  and its session);
- words it for a server, never "box":

  | | A workspace (today) | A server |
  |---|---|---|
  | Title | Send this to Acme? | Send this to peel? |
  | Line | To Acme's assistant (@acme) in Hive, as you | To Jamie on peel.stakwork.ai, as Evan |
  | Always | Always allow for Acme | Always allow for peel |

  "Evan" is `BoxLink.person`, who the person is there.

The Always rule is the workspace's: `ApprovalRules` on `(strut/run-workflow,
peel/orchestrator)`, that server's Jamie only. Hive's own
revocations (`stadeum(willKeep:)`, `stadeumDisconnected`) revoke only
workspaces' rules, never one whose peer is a linked server's id. The
server's row in Account › Connections › Stadeum servers (`BoxesSection`)
gets the two lines the workspace row has: "Asks you before each request"
or "Sends without asking", with Ask first.

### The `＠` picker

The Mac's composer in the agent's DM (`ComposerView.suggestions`) lists
the servers on strut after the workspaces: the short name as the title,
the host under it, a server icon in place of the workspace's, matched by
either, inserting `@peel`, its id, as a workspace's row inserts its own
(D1). No new words.

## What does not change

- `Stadeum.live`, `HiveLink` and `Profile.hive`: no server in them, ever.
  So nothing that reads them sees a server: Hive's calls (`callLink`,
  `CallStore.startSettings`), a tribe's Jamie (`jamieOptions`, `setJamie`),
  Talk (`talkHomes`), the workspaces' apps (`refreshApps`,
  `pinnedApps(of:)`, `Stadeum.apps`), the iPhone's `Stadeum.opening`.
- `personalOrchestratorSystem` is rendered for the Hive actor only, as
  now; strut is started again only when the Hive actor changes, never for a
  server (the description is read live).
- `BoxLink` and `Profile.boxes`; a server's own page, apps
  (docs/box-apps.md, read from the server directly), places and calls.
- The workspaces' cards, rules and records, but for the revoke rule
  above.

## Strut: no change

The box side has what it needs since strut#737: Peel's token for a server
is a person token, so it launches `orchestrator` (`peer: person`), reads
every GET (the read-through's), and joins the member's room. Peel's side
needs `PUT /peers/:id` with a token, which every pin has.

**Is strut#961 the seam for Peel's per-person token? No (D6).** #961 (a
person's own token beside a record's, `PUT /peers/:id/people/:actor`,
merged 2026-11-30) is for a strut many people share: Stadeum central, where
the peer token must be each person's. Peel's strut is one person's, so the
record's own token is already theirs. Keying it by an actor would key it by
the run's principal on Peel's strut, which is the Hive actor, and none
without Hive: a server would then reach nobody unless Stadeum is paired,
and Peel's strut pin would have to move past #961 for nothing. #961 is the
seam one hop further: Jamie on peel.stakwork.ai reaching another server as
Evan (stadeum's `plans/peering.md` step 4). This plan composes with it.
Peel hands the turn to peel's Jamie, which reaches the next server with
Evan's own token there. Its deliverables come back tagged with the next
hop (`via`), and they open through both read-throughs
(`/peers/peel/peers/<next>/…`), which runner and Peel already
take.

## Other devices

The `＠` picker in the agent's DM is the Mac's alone: the iPhone's composer
suggests a tribe's people only, and Android's a chat's. The hand-off runs
on the Mac's strut and its card on the Mac, so a message typed on the
iPhone or Android to the agent ("@peel …") is handed off all the same once
the Mac does it. What the other devices need is to open the reply's
deliverables: a handle on `/peers/peel/…` finds no workspace
there (`Stadeum.opening` answers `.notPaired`). With D5 each looks for a
linked server with that id (one no workspace there has, the Mac's own
rule) and opens the rest of the path on the server, as its member (the
iPhone's `Boxes.page(onServer:)`, over `Boxes.home(of:)` with `showing`,
the path box-tribe cards use; Android's `BoxesModel.page`). Only in the
agent's DM: in a tribe anyone could have named the server.

## With the sibling plans

- **A server's apps** (docs/box-apps.md, built): read from the server
  directly, keyed `box:<url>#<name>`, the source its short name. A server
  on Peel's strut could also serve its apps through the read-through, but
  that plan chose not to, so it works on the iPhone and while strut is
  away. Nothing here changes it. The one seam both share is the short name
  (`BoxLink.title`), which is the record's label here.
- **A server's proposals** (being planned): the server's Jamie may propose
  during a hand-off, on the server, as the member. Reading and deciding them
  is that plan's; this plan reads none. If it needs a key for a server
  beside `ProposalKey`'s workspace, the peer id here (D1, the short name)
  is one no workspace has.

## Built: item 1 (2026-11-30)

- **PeelCore** (`BoxLink.swift`, "A server as a peer of Peel's own
  strut"): `BoxLink.peerID` (the short name), `strutRecord` (the record, with the
  description naming the member's actor), `ownsSession` (the member's own
  thread, strut's id rule through `Handle.isID`) and
  `BoxLink.peers(of:besides:allowsLoopback:)`, the one rule for which
  servers go on strut.
- **PeelUI**: `AppModel.serverPeers` (that rule over the linked boxes and
  `stadeum.live`, what every caller reads) and `server(of:)`, the server a
  deliverable's first hop names. `Boxes`: `peers(besides:)`;
  `linksChanged`, called after a link is kept, renewed, let go or
  forgotten, never on open or close; `page(on:showing:title:)`, a
  deliverable from the agent's DM on its server as the member, the first
  hop taken off (`OrgPageRequest.showing(_: OrgPage, title:)`).
- **PeelAgent**: `peerRequest(from:servers:workspaces:)` reads the call's
  `session`, and cards it only as what Peel put on strut: a linked
  server's (`PeerRequest.server`) where strut's record for its id points at
  that server (`Seller.base`), else a workspace's where it points at that
  workspace; anything else (a record a failed sync left, one pointing
  elsewhere) is refused, never carded as anyone's. A `session` or
  `workflow` that is not a name counts as more than the card shows. Once allowed, a server's call
  is read again and sent only if it still goes to the same member there. `DeviceActions.peerCall` words a
  server's card and refuses a call to its Jamie whose session is missing or
  not the member's own, and one to another of its workflows naming
  another's ("Not sent: a request to peel names the session
  alice/<conversation>, the user's own thread there."). A server's Always
  is kept under `box:<url>#<actor>` (`serverRuleTarget`, `isServerRule`),
  so it never covers a workspace or another member. Peel's prompt section
  (`Orchestrator.workspacesPrompt`) has the servers' paragraph.
- **Mac**: `syncHive` is `syncPeers(on:)`, the workspaces and
  `serverPeers` together, one at a time, a sync asked for the same strut
  while another waits to start joining it (`MacStadeumHost.peerSync`,
  `peerSyncWaiting`), only on the strut it was asked for; one that fails
  is said with the workspaces and the servers and tried once more a minute
  on. Closing the account forgets all of it. The Hive callers read the apps after it. What a sync that went
  through put is kept (`syncedServers`): the card's reader passes only the
  servers still that member there (`askableServers`) and `stadeum.live`.
  The servers' Always rules follow strut (`revokeServerRules`) as the
  agent opens, after each sync and when a link changes (`serversChanged`,
  the `Boxes` hook, set in `openHive`, which also syncs while strut runs);
  `revokeWorkspaceRules` skips servers' rules. The agent chat's `＠` lists
  the servers after the workspaces (short name, host beside it,
  `server.rack`). Account › Connections › Stadeum servers: a server the
  agent can ask says "Asks you before each request" or "Sends without
  asking", with Ask first (`AskingLine`, `AskFirstButton`, shared with the
  workspace row; `AppModel.peerRule`).
- **iPhone**: `AgentArtifactLine` opens a server's deliverable from the
  agent's DM on that server, named by its short name; not in a tribe, and
  never for one a workspace there opens.
- **Tests**: `BoxLinkTests.aServerGoesOnPeelsStrutUnderItsShortName`;
  `HiveTests.aHandOffIsAServersOnlyWhereStrutsRecordPointsAtIt`,
  `aServersCardNamesItAndOnlyTheMembersOwnThreadGoes` (the words, the
  refused threads, the Always key) and
  `aServersJamieIsAskedAsTheMemberInTheirOwnThread` (two staged struts, the
  second a server with a person token it minted for alice: the record under
  the short name, nothing reaching the server before the card, the card's
  words, and once decided the server's Jamie answering as alice in
  `alice/peel/agent-1/dm`, nothing under `peer/`);
  `BoxesTests.aServersLinkIsFollowedAndItsJamiesDeliverableOpensOnIt`. The
  stand-in model's reply (`ModelStub.toolUse`) moved to PeelTestSupport,
  shared with the integration journeys.
- **Checked offscreen** (`check-app.sh`, a stand-in server): linked, and
  its row in Connections asks first. The `＠` picker was not reached: a
  development profile's agent chat takes no message unless its agent runs
  (`-strut YES`) and is set up on a Sphinx server.
- **Reviewed**: `/simplify` (four angles), an independent adversarial
  review, `/security-review` (nothing at the bar) and `/code-review`
  (xhigh). Their fixes are in.
- **Left, from the reviews**: a refusal the agent reads ("must name the
  session alice/<conversation>") is worded as the workspace refusals are,
  and was not seen in the DM; the iPhone decides a deliverable's server
  with its own Stadeum pairing and links, not the Mac's (a workspace on the
  Mac only, named like a server here, opens on the person's own server);
  `HivePeer`, which now also holds a server's token, prints it (its own
  `description` field takes the name a redaction would need); the
  stand-in journey's local `call` and polls beside the integration tests'
  `strutCall` and `eventually`, in a target this one cannot import.

## Built: item 3 (2026-11-30)

- **The pin.** `Vendor/runner.lock` is at sphinx `19b9225c` (#451, the
  daemon's proposal posts, after #450). Runner's own dependencies did not
  move, so `Vendor/runner.Cargo.lock` stands. Stage it again once per Mac
  (`scripts/stage-bridge.sh`); a stage from before #450 refuses a
  hand-over with no Hive actor.
- **The hand-over.** `BundledBridge.usePeers(actor:tokens:actors:)` sends
  runner's `PUT /peers { actor?, tokens, actors }`. The Mac's
  `handPeersToBridge` (was `handHiveToBridge`) hands over the whole set
  each time: the workspaces' tokens under the Hive actor (none without a
  pairing), and the linked servers', each under its member's actor. Only
  what the last sync that went through put on strut, at the same address
  (`syncedWorkspaces`, `syncedServers`), and none after a failed one, so a
  token never meets a record strut holds for another peer under its id; a
  workspace's id wins over a server's. So `MacStadeumHost.unpaired` is
  gone: a hand-over after a disconnect simply holds no workspaces.
  `syncPeers` hands over at the end of every sync, so a link, renewal,
  Forget or let-go (the `Boxes` hook) reaches runner too, and drops what it
  did if strut started again or the account closed while it ran; the
  bridge's start still hands over once it runs. A failed sync is tried
  once more a minute on; until one goes through, runner holds no rooms.
- **Tests.** `BundledBridgeTests.theStagedRunnerTakesEachPeersActor` (with
  `PEEL_BRIDGE_STAGE` at the new stage: a Hive actor or none, a server's
  own, none clearing, a bad actor refused). The journey
  `Orchestrator.aServersJobReachesTheDM` (local stack, two staged struts,
  the staged runner): Alice asks her agent to ask her server; the card is
  the server's; its Jamie starts a job; the job's end reaches her room
  there, which runner holds under her member's actor, and the DM wakes with
  its result.
- **Left, from the reviews.** Runner matches a token to a strut by peer
  id alone, and keeps what it was last handed across a restart. When an id
  changes hands between launches (a server's short name taken by a Hive
  workspace, which needs both a clash and a restart), runner's first rooms
  after the restart use the stored token against the new record for a few
  seconds, until Peel's hand-over replaces it. The fix is runner's: take
  each token's base URL beside it and open a room only where strut's
  record has that address. `handPeersToBridge` itself is checked by the
  journey's runner half and by reading, not by a test of its own.
- **A server that moves.** Runner's room uses the address strut's record
  holds, which is the one Peel linked. A server reached at a new address
  keeps working there while its old address still answers. Linked again at
  the new address, the second link has the same short name, so the first
  keeps it until it is forgotten (item 1's rule). Nothing here assumes an
  address never changes, and nothing follows a move by itself.

## Built: Jamie asks Jamie with no card (2026-12-31)

Asking a linked server's Jamie something in the Jamie app needs no
approval. This replaces D3 for that one call: in the turn of a message the
person sent from the Jamie app, `strut/run-workflow` on a linked server
with `workflow: "orchestrator"`, only `prompt` and `session` in the input,
and the member's own thread as the session, runs at once. strut lets it
past the gate (`asksOwnAssistant` in its `strut/run-workflow`, from the
member's name in the person token), and the answer is the call's result, in
the same turn, so the agent relays it itself. The Jamie there still asks
before it changes anything.

Everything else still waits on its card:

- A turn with nobody there to have asked: the wake after a job ends, and a
  job. What a job read on the web would otherwise decide what is sent to
  the server.
- The agent's DM. The bridge launches its own wakes there as it does the
  person's messages, so strut cannot tell them apart.
- Another workflow there, a call holding `params`, `version`, `job` or more
  input, a thread not the member's, and a workflow run's own step
  (`workflowCall`).

So the card's "Always allow" and Ask first on the server's row stay. The
row says nothing while there is no such rule: "Asks you before each
request" is no longer true of the Jamie app.

When the Jamie there answers that it started a job, the job's end comes back
to the chat that asked: in the Jamie app strut waits for it and wakes the
chat (its `src/peer-jobs.ts`), in the DM the bridge does, from the server's
room. The Jamie there is not woken: the one here reads the job's own reply
and sums it up.

## Work items

Separate PRs, each from its repo's default branch, never stacked. 1 and 2
start now; 3 starts once 1 and 2 have merged; 4 any time after 1 is
decided.

| # | Repo | What | Checked by | Risk |
|---|---|---|---|---|
| 1 | peel | Servers as peers: `boxes.peers` (the id, the rules for which go on), the `Boxes` hook, `syncPeers(on:)` with both lists, the description, Peel's prompt paragraph, `PeerRequest.session` and the server on it, the card's words and session check, Always per server and Hive's revokes left alone, the row's two lines and Ask first, the `＠` picker; the iPhone opening a server's deliverable in the agent's DM (D5). Docs: this file, box-link.md "Decided" (a server is a peer on Peel's strut, still not in `Stadeum.live`), connectors-and-authoring.md §6, agent-on-strut.md, `AGENTS.md` | `HiveTests`-style on a staged strut: servers put beside workspaces, a renewal's token put again, Forget and let go taken off, one with a bad actor or a workspace's id left off. `DeviceActionsTests`: the card's words, a wrong or missing session refused, Always per server, a Hive renewal keeping it. A journey on two staged struts, one standing in for the server with a person token: the card, the call as the member, the thread under the member's actor. `check-app.sh`: the picker lists the server. `BoxesTests`: the iPhone's opening | high (a token sent to a server, consent, untrusted input) |
| 2 | sphinx (runner) | `PUT /peers { actor?, tokens, actors? }`: `actor` optional; `actors`, each peer's own actor where it is not `actor`. A room opens for each peer with a token and an actor (its own, else `actor`), and the DM session a job's `run.end` wakes is its `startedBy.session` under that peer's actor. Hive's calls unchanged | Runner's tests: a server's room with its own actor wakes the DM; a workspace's as before; no actor, no room | medium |
| 3 | peel | Move `Vendor/runner.lock` past 2; hand runner the servers' tokens and actors beside the workspaces' (`handHiveToBridge` → one hand-over), again on every change the hook sees | `BundledBridgeTests`; the journey of 1 with a job on the stand-in server ending into the DM | high (tokens) |
| 4 | peel-android | A server's deliverable in the agent's DM opens on the server, as the member (D5) | JVM tests beside `AgentArtifactTest` and `BoxesTest` | medium |

## Decided (Evan, 2026-11-30, in bold)

- **D1. A server's peer id and handle.** **Its short name (`peel` for
  peel.stakwork.ai), as id and label; `＠` inserts `@peel`.** Evan
  overruled the first default, the host as the id: "short name is better.
  All hive workspaces will go away", and no names clash. A short name a
  workspace or an earlier-linked server already has waits off strut until
  the other goes.
- **D2. The thread on the server.** **The member's own,
  `<actor>/<conversation>`, and the Mac sends no call naming another:** one
  thread per DM conversation, listed among the member's conversations on
  the server, never shared. Or whatever the model sends (an id not the
  member's goes under `peer/…`, shared by name with anyone who sends it).
- **D3. Consent.** (In the Jamie app, no card since 2026-12-31, above.) **The workspace card and its Always allow, per server;
  revoked by Forget, by the server letting Peel go, or by linking as
  another member; Ask first on the server's row.** Or a card every time,
  with no Always for servers.
- **D4. A server's jobs reporting later.** **Yes: runner holds the
  member's room on each server (items 2 and 3).** Or the hand-off's own
  reply only, and the person asks again for a job's result.
- **D5. Other devices.** **The iPhone (in item 1) and Android (item 4) open
  a server's deliverable from the agent's DM on the server, as the
  member.** Or Mac only for now: elsewhere such a deliverable says it isn't
  paired.
- **D6. strut#961.** **Not used by Peel: the record's own token is the
  person's, on a strut that is one person's; no strut change and no pin
  move.** Or the person's token under the Hive actor
  (`PUT /peers/:id/people/:actor`), which needs Stadeum paired and the pin
  past #961.

## Not in this plan

- Peel Home on a home server: Peel puts no peers on its strut, for
  workspaces or servers; that is docs/always-on.md's.
- A server's proposals, apps, Talk and calls: their own plans
  (docs/box-apps.md, the proposals plan, docs/talk.md, docs/jamie-calls.md).
- A server's Jamie reaching other servers: the server's own peers
  (strut#961, stadeum `plans/peering.md`). Peel only opens what comes back.
