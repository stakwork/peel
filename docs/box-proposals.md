# A linked box's proposals in Peel

> **Removed from Peel Mac and iOS (2026-12-26).** Peel no longer displays
> server-originated proposal cards (neither at the bottom of the Mac local
> agent chat nor under Jamie's posts in tribe chats on Mac or iOS) and no
> longer polls linked servers for pending proposals. Linked-server proposals
> are approved in those servers' Jamie apps instead; Peel's own inline local
> approval cards (`source == .local`, `DeviceRequestLine`,
> `AgentApprovalCard`, `AgentWaitingCard`) remain intact. Where this file
> describes Peel's linked-box proposal cards and polling, that is historical
> context.

> **Hive is gone from Peel (2026-12-07).** Peel no longer pairs with Hive,
> calls through it or links tribes through it; it links only to Stadeum
> servers, through their Jamie app ([box-link.md](box-link.md)). Where this
> file describes Hive (its pairing, its workspaces as peers, call tickets,
> tribe links), that is the record of what was built: none of it is in
> Peel.

Status (2026-11-30): **decided; Peel's Mac and iPhone side built** (work
item 3, stakwork/peel `feature/box-proposals`). Evan took every default at
the end (D1–D8). Items 1 (strut), 2 (the daemon) and 4 (Android) are their
own PRs. What item 3 built is in [jamie-tribes.md](jamie-tribes.md), "From a
box", "Proposals".

Built beyond the plan's words: the post's `conversation` must be a host's
own (`host/<host>/…`), so a post naming the person's own Jamie app chat
reads as none; a proposal the Mac's list gave never becomes a post's card;
and Peel decides a box's tribe card only for the reader the record names,
whatever asks.

Revised 2026-12-16 (D5): an admin accepts an admin-only proposal from
Peel. The host names the person's role on the challenge that links Peel,
strut keeps it on the link and says it as `viewer.admin` on the proposal
reads (stakwork/strut#1362), and Peel offers Accept where the box last
said so (§1.1). Admins who linked Peel before link once more.

## Why

A strut proposal is a tool call that waits for a person's yes before it
runs: a `package/install`, an `app/grant`, a delete (docs/agent-on-strut.md,
"Built: proposal cards"). Peel shows and decides them for Hive workspaces
only:

- **In a tribe**, Hive's Jamie posts "Waiting for <owner> to approve:
  <title>" with a stub of each proposal in `metadata.strut.proposals`. Peel
  draws its card under the post, fills it from the workspace's strut with
  the person's token, and the decider answers with a reply. Hive decides
  and posts the outcome for everyone ([jamie-tribes.md](jamie-tribes.md),
  "Proposals in a tribe").
- **At the end of the agent chat** (Mac), Peel lists the person's own
  pending proposals on each workspace and decides them there with the
  person's token (`ProposalWatch.orgCards`, `HivePeer.decide`).

None of it knows a box. A box's Jamie (its Sphinx daemon, a host of the
box's strut) posts "Waiting for <linker> to approve in the Jamie app:
<title>" with `metadata.strut = { conversation, proposals: [{ id, title }] }`.
That names no box and carries no `step`, `status` or `url`, so Peel draws
no card (`StrutProposals` needs a `workspace`). The person has to go to
the Jamie app on the box. Evan wants Peel's UX with a box to match Hive's.

This plan builds on stakwork/peel#637 (open): a box Jamie's deliverables
as cards, `metadata.strut.box` read with `Seller.base`, opened only on the
box linked at exactly that address, as its member. The Peel work item
starts from `main` once #637 has merged. It is not stacked on it.

## What strut and the daemon do today

From strut's `specs/API.md` §12 and `src/proposals.ts` (`visibleTo`), and
stakwork/sphinx `wasm/daemon/src/strutservice.ts` on `master`.

- **A person token** (the token Peel holds for a box, `BoxLink.token`):
  - **lists** only the proposals made in its own threads, where
    `by.conversation` is `<actor>` or `<actor>/…`. That covers the person's
    Jamie app chats on the box, and a launch their own strut makes there.
  - **reads any proposal by id** (`GET /proposals/:id`).
  - **decides** only a proposal whose `by.actor` is its actor. It accepts
    one only an admin accepts (`approver: "admin"`) only when its link was
    made as an admin's (strut#1362: the host names the person's role on the
    challenge Peel signs, and strut keeps it on the link). Any other is a
    `403 admin_required:`, and a reject still goes.
  - **is told whether it is an admin's**: `GET /proposals` answers
    `{ proposals, viewer: { admin } }`, and `GET /proposals/:id` the record
    with `viewer` on it (strut#1362). A strut from before sends no
    `viewer`.
- **A box Jamie's tribe proposals** are made in host conversations
  (`host/sphinx/…`). So the person token never lists them. It reads them
  by id, and the person the turn ran as (`by.actor`) decides them.
- **The daemon's post** has two texts (`post`, `decide`):
  - In a tribe that tells Jamie who is speaking (`named`): "Waiting for
    <who> to approve: <title>". A reply from that person's key with a word
    from a fixed list (`yes`, `approve`, `no`, `reject`, …, `decisionOf`)
    decides it on strut as them. The daemon replies "Approved: <title>",
    "Rejected: <title>" or "Approved, but it failed: <title>: <error>",
    with **no metadata**.
  - Anywhere else: "Waiting for <who> to approve in the Jamie app:
    <title>". A reply there is answered "<who> approves this in the Jamie
    app."
- **A host reads no proposal record and no proposal feed.** `visibleTo`
  answers only `full` and `peer:person`, and a host key is scope `host`.
  So a proposal decided anywhere but by a reply (in the Jamie app, or in
  Peel with the person's token) is never posted in the tribe.

## Design in one paragraph

The daemon's proposal post names its box and carries the same stub Hive's
does (`{ id, step, title, status, url }`). Peel draws the card under it on
all three apps. For a reader linked to that box, Peel fills the card from
the box's record, read by id with the reader's own token. The reader whose
link is the record's `by.actor` gets the card's two buttons. **Peel
decides on the box itself**, `POST /proposals/:id/decide` with that box's
token, in every tribe, whether or not it names senders. The daemon posts
the outcome under the post for any decision, wherever it was made, with
`metadata.strut.proposals` as Hive's outcome carries it. For that, strut
lets a host read its own conversations' proposals and their feed. On the
Mac, the person's own pending proposals on each linked box join the
workspaces' at the end of the agent chat.

## 1. What Peel shows

### 1.1 The card under a box Jamie's proposal post (Mac, iPhone, Android)

**Reading the post.** `StrutProposals` reads `metadata.strut.box` where
there is no `workspace`, as #637 reads a reply's. It uses `Seller.base`,
the same reader the kept link's address went through, and keeps the
post's `conversation`. The source of each entry is a new
`ProposalSource.box(URL)`, stored as `box:<address>`, which no peer id can
be (`JamieSource` already relies on this). The entries are read exactly as
Hive's: one with a `url` is a proposal the post made, one without is an
outcome, and up to ten per post. A post from today's daemon (`{ id, title }`,
no `box`) reads as none, and its text stays as it is.

**Filling the card.** Peel uses the same three moments as Hive's
(`ProposalWatch.fillCard`): the post is taken up, the card is opened, an
outcome for it arrives. It never reads on a timer. The read is `GET
<box>/proposals/:id` on **the kept link's address, never the post's
string**, through `Boxes.asMember`: a 401 renews the token once, and a box
that refuses even a renewed token is let go, as Open does.

- **The record is the card** only when its `by.conversation` is the post's
  `conversation`. A forged post can't surface a proposal from somewhere
  else, such as the person's own Jamie app chat. Otherwise the card stays
  the post's title.
- **Not linked to that box:** the card stays the post's title with
  #637's line, "<host> isn't linked here". Nothing is requested.
- **Linked, but the box answers 404 or 403, or nothing:** the card stays
  the post's title. A silent box is tried again a few times, longer apart,
  as Hive's is.

**Whose buttons.** On a box, the decider is the reader whose `BoxLink.actor`
on that box equals the record's `by.actor`. Only they get the card's two
buttons (and Return and Escape on the Mac, as today). Everyone else sees
the card and its badge, with no line of its own: the post's text above it
already says who decides. There is no tribe-owner fallback, as Hive has
with no record read: the owner holds no token that decides another
person's proposal.

**Only an admin accepts it** (`approver: "admin"`, which Peel reads from
now on): the decider sees Reject alone and "Only an admin of <name> can
accept this.", unless the box last said they are an admin there
(`viewer.admin`, `ProposalWatch.onlyAdminAccepts`). Then they get Accept,
and Return, as on any card (D5). Every read of a box says it again: the
pending list, and a card read from the box. A tribe's pending card only an
admin accepts is read again each time its decider opens it
(`ProposalWatch.opened`). That covers a restart and a link made again, on
the iPhone too, which reads no lists. The same rule holds wherever Peel decides with
a person token, as on a box's card at the end of the agent chat.

### 1.2 The person's pending proposals on each box (Mac)

`ProposalWatch.listPending` reads each linked box beside the workspaces:
`GET <box>/proposals?status=pending` as the member (`asMember`), on the
same clock (45 s in front, 5 min behind). These are the proposals of the
person's own threads there: their Jamie app chats, and what the box's
Jamie proposes during a hand-off from Peel's own agent
([box-agent-peer.md](box-agent-peer.md), stakwork/peel#641, which runs it
as the person in `<actor>/<conversation>` and reads no proposals itself).
They are read from the box directly, keyed `box:<address>`, never through
Peel's strut. This plan doesn't depend on that one.
They join `orgCards` at the end of the agent chat, under the box's short
name (`BoxLink.title`, as the apps plan, [box-apps.md](box-apps.md), names
a box). They are decided there with the box's token, as a workspace's are.
A tribe's proposal is never listed here: strut doesn't list host
conversations to a person token, and the rule "a tribe's card is under
its post, never here too" stands.

The iPhone and Android have no end-of-chat cards for Hive either. They
get none for a box (D6).

## 2. Deciding

- **One path: Peel decides on the box** with that box's token, `POST
  <box>/proposals/:id/decide { action }`, through `asMember` (D1). This
  covers the card under a post and the card at the end of the chat. Peel
  never sends a reply to decide a box's card, and the daemon's
  reply-to-decide stays as it is for the official apps (D3).
- **Only on the box linked at exactly the post's address.** The address is
  compared with `Seller.base` on both sides, as #637 does, and the request
  goes to the kept `BoxLink.url`. A forged `box` gets nothing: no read, no
  decide, no token.
- **Strut is the gate:** only `by.actor`'s token decides, and an
  admin-only accept only from a link made as an admin's. Peel offering
  the buttons to the right reader is a courtesy, not the check.
- **The answer:** the same cases as a workspace's (`ProposalDecided`).
  - 200 is the record after the decision. The decider's card moves at once
    to Applied, Rejected or Failed (`KeptProposal.take(read:)`, which never
    moves a card back behind the posts).
  - 409 takes the record as it stands.
  - 403 says "Only an admin of <name> can accept this." for
    `admin_required:` (demoted since: the box is not taken as saying they
    are an admin until it says so again; on a card only an admin accepts,
    Reject alone says it), else "You can't decide this one here."
  - 400 is strut's words. 404 is "<name> no longer has this proposal."
  - No answer is "<name> could not be reached, so nothing was decided. Try
    again in a moment."

  `<name>` is the box's short name. The card shows Accepting… or
  Rejecting… while the call runs (`ProposalWatch.deciding`). An accept
  runs the step before strut answers, so this can take a while (Peel waits
  up to 120 s, as for a workspace).
- **PeelCore:** the three calls `HivePeer` makes today (`pendingProposals`,
  `proposal`, `decide`) move onto one strut proposals client over (address,
  token, name). `HivePeer` and `BoxClient` both use it, and a 401 from a
  box is `BoxClient.TokenRefused`, so `asMember` renews.

## 3. The outcome in the tribe (the daemon, with strut)

Everyone in the tribe sees how it ended, as with Hive.

- **One outcome post per proposal and final status.** The daemon posts it
  for a proposal it posted, whatever decided it: a reply in the tribe,
  Peel with the person's token, or the Jamie app. Its outbox id is
  `outcome:<post id>:<status>`, so the reply path and the feed path never
  post it twice. It goes in the post's thread, as today's reply outcome
  does. The words are today's: "Approved: <title>", "Rejected: <title>", "Approved,
  but it failed: <title>: <error>".
- **Its metadata** is Hive's outcome shape: `{ box?, conversation,
  proposals: [{ id, step, title, status, error? }] }`, with no `url`. Peel
  already ends a card from this, taken only from the same poster in the
  post's thread (`KeptProposal.take(outcome:at:)`).
- **How the daemon learns of a decision made elsewhere:** it follows
  strut's proposal feed, `GET /proposals/changes?wait=55000`, and reads
  the record by id when one of its posted proposals reaches `rejected`,
  `applied` or `failed`. This needs strut's item 1 (§5). Against a strut
  without it, the feed is refused: the daemon notes that once, and posts
  outcomes from replies only, as today.

## 4. What the proposal post carries and says (the daemon)

```json
{ "strut": {
    "box": "https://strut.peel.stakwork.ai",
    "conversation": "host/sphinx/3f9a0c21b7e4",
    "proposals": [ { "id": "p_3f9a…", "step": "app/grant", "title": "Let Board read your calendar",
                     "status": "pending", "url": "/proposals/p_3f9a…" } ] } }
```

- `box` is the base the daemon already keeps from `PUT /hosts/me`
  (sphinx#449), and absent when strut gave none.
- `step`, `status` and `url` come from `run.end`'s brief, which carries
  them. The daemon's `proposalsOf` keeps them.
- There is no `card`, `summary` or `input`. Hive's stub is about 150
  bytes, and the 2 KB limit stands.
- **The text** (D2): "Waiting for <who> to approve in Peel or the Jamie
  app: <title>" where it said "in the Jamie app", and "<who> approves this
  in Peel or the Jamie app." for a reply there. Where the tribe names
  senders, the text is unchanged: a reply still decides it.

## 5. Strut

**Item 1: a host reads its own conversations' proposals.** `visibleTo`
admits scope `host` for a proposal whose thread is under `host/<its
name>/`. The host scope already "reads them" and decides their proposals
(`auth.ts`). Each such conversation's turns already carry its proposal
briefs, so nothing new is exposed. Three reads follow from one rule:

- `GET /proposals/:id`
- `GET /proposals` (its own conversations')
- `GET /proposals/changes` (the feed's filter is `visibleTo`, so the host's
  name goes with the scope)

`specs/API.md` §12 and the host scope's comment say so. A test in
`src/proposals.test.ts` or `src/proposal-feed.test.ts`: a host sees its own
conversations' proposals, and not another host's, a person's or one with
no thread.

No other strut change. A person token already reads by id, lists its own
and decides its own.

## 6. Why it is safe

Any member of a tribe can write any `metadata` on their own post.

- **A forged `box`** is a box the reader isn't linked to, or a string that
  `Seller.base` refuses. It gets a title and "isn't linked here", and no
  request at all. A token goes only to the kept link's own address.
- **A forged entry on a box the reader is linked to** reads a record by
  id, which the person token may already read. The card is that record
  only when it was made in the post's conversation. Its words are
  strut's, never the post's: the post's `by` is never read, as today.
- **Deciding** is the person's click, on strut's own card, with strut's
  own gate. A forged post can at most show the decider a real proposal of
  theirs from that tribe conversation, which is what the real post shows.
- **The outcome** moves a card only from the poster of the card's post,
  in its thread, as Hive's does. The decider's own card follows strut's
  answer.

## 7. The three apps

| | Mac | iPhone | Android |
|---|---|---|---|
| Card under a box Jamie's post | yes, `TribeProposalCards` | yes, new phone card (Hive's tribe cards come with it, D7) | yes, box only (D8) |
| Filled from the box, decided there | yes | yes | yes |
| The person's pending ones on a box | end of the agent chat | no (D6) | no (D6) |
| Words | the box's short name, #637's "isn't linked here" | the same | the same |

Never "box" in words a person reads (Evan's ruling on
[box-apps.md](box-apps.md)). A server is called by its short name.

## 8. Work items

Each is its own PR against its repo's default branch, never stacked. Each
works without the others, so they merge in any order. Only the end-to-end
check waits for all four.

1. **strut: a host reads its own conversations' proposals** (§5). Small;
   risk: medium (a read scope).
2. **sphinx (`wasm/daemon`): the box's proposal post** (§3, §4).
   - `box` and the stub on the proposal post.
   - The outcome's metadata.
   - The outcome for any decision, from the feed, once per status.
   - The text.
   - The stand-in strut (`test/strutkit.ts`) answers the feed.
   - README.

   It works against a strut without item 1 (outcomes from replies only).
3. **peel: a box's proposals, Mac and iPhone** (one PR, D4). Starts from
   `main` after #637 merges.
   - PeelCore: `ProposalSource.box`, `StrutProposals` reading `box` and
     `conversation`, `ProposalRecord` reading `approver` and
     `by.conversation`, the shared proposals client.
   - PeelUI: `ProposalWatch` fills, decides and lists a box through
     `Boxes` (`asMember`). The decider is by `BoxLink.actor`. The watch
     opens on the iPhone too, for tribe cards only (no lists, no
     `readLocal`).
   - Mac: `TribeProposalCards` and `orgCards` take a box.
   - iPhone: a tribe proposal card under the post (`MessageRows`), decided
     by a tap.
   - Tests:
     - `ProposalTests`: a box post read; a forged or unlinked box read as
       none of the box's; the conversation check; `approver`.
     - `ProposalWatchTests` on a stand-in box: filled and decided as the
       member; a 401 renewed once; nothing sent to an address not linked;
       the decider by actor; an admin-only card with Reject alone; the
       outcome post ending it.
     - `BoxesTests`.
   - `scripts/check-app.sh` with a stand-in Jamie post (`peel send
     --metadata`) and a stand-in box.
   - Risk: high (a token sent to a server, untrusted metadata deciding
     where, a decision that runs a step).
   - Updates `jamie-tribes.md` ("From a box"), `box-link.md`, `AGENTS.md`
     and this file.
4. **peel-android: a box's proposal cards in a tribe**, in its own phase
   file, the next free number when it starts. It ports what item 3 reads
   and decides for a box (§1.1, §2) to `AgentArtifact.kt`'s neighbours,
   `BoxesModel.asMember` and `ConversationScreen`: the kept proposals
   table, the card, the decide. It matches item 3's source key
   (`box:<address>`), checks and words. JVM and Robolectric tests as phase
   58's.

**End to end**, on peel.stakwork.ai once items 1 and 2 are deployed:

1. In Tom's tribe, `@jamie` asks for something that needs approval (an app
   grant).
2. The asker's Peel, linked to the box, shows the card filled, with
   buttons. Another member linked to it sees the card without buttons. A
   member not linked sees the title and "isn't linked here".
3. Accept in Peel: the card shows Applied, and Jamie's outcome reply ends
   it for everyone.
4. The same once from the Jamie app: the outcome reply comes, and Peel's
   cards end.
5. An admin-only step: Reject alone for a member; Accept for an admin who
   linked Peel since strut#1362.

## 9. Decided (Evan, 2026-11-30: every default, in bold)

| # | Question | Decided | Why |
|---|---|---|---|
| D1 | How Peel decides a box's tribe card | **On the box with the person's token**, in every tribe | It works where the tribe doesn't name senders (Android does not mark Jamie to know who is speaking; a box's Jamie may not be marked yet), strut is the gate, and nothing depends on matching words. The alternative is Hive's path, a reply the daemon decides, which only works where the tribe names senders |
| D2 | The post's text | **"in Peel or the Jamie app"** where it says "in the Jamie app"; otherwise unchanged | It tells the decider where they can answer. The alternative is to leave the text as it is |
| D3 | The daemon's reply-to-decide | **Kept**, for the official apps; its outcome gains metadata | Already built, and the only path for a reader without Peel. Peel never uses it for a box |
| D4 | Mac and iPhone | **One PR** | The model is shared; the iPhone adds a card and a tap. The alternative is two PRs, the iPhone's after the Mac's merges |
| D5 | An admin-only proposal | **Reject alone, and "Only an admin of <name> can accept this.", unless the box says you are an admin there.** Revised 2026-12-16: an admin gets Accept | A button that always fails is worse than none. The host names the person's role on the challenge that links Peel, strut keeps it on the link and says it as `viewer.admin` on the proposal reads (strut#1362), so an admin's accept goes; the token and its renewal are unchanged. Admins who linked Peel before link once more. A signed challenge for each accept, with a sync of roles, was the alternative, and was rejected |
| D6 | The person's pending proposals on a box | **Mac only, at the end of the agent chat, as a workspace's** | It mirrors Hive, which the iPhone and Android don't list either. The alternative is not listing a box's at all, leaving them to the Jamie app |
| D7 | Hive's tribe cards on the iPhone | **They come with it**: the iPhone's new card draws any tribe proposal | The watch and the card are shared, and skipping them would take a filter. The alternative is box cards only on the iPhone |
| D8 | Android | **A box's tribe cards only** | Android has no proposals at all yet, and Hive will go away in time. The alternative is to port Hive's tribe cards too |

## Not in this plan

- A box's proposals in the iPhone's or Android's agent chat.
- Notifying the decider of a waiting proposal beyond the tribe's own
  message.
- Deciding with an edit to the input, or a reject's reason.
- The conversation as a card, or the Jamie app opened at it.
- The official Sphinx apps: they show the text.
