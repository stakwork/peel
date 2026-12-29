# Approving a server's requests (strut-run)

strut-run runs signed workflows on a server. A person approves each action by
signing that exact request; an agent may only look, and only for the time a
person gave it ("An hour of looking", below). Peel is where the person
signs: a page can ask for an approval, but it can neither show one nor give
one. What is signed is Baklava (`stakwork/baklava`), a format for signed
permission that knows no app; strut-run adds its own terms and actions
(`docs/FORMATS.md` in its repo). This is what Peel does with them.

Built for the Mac, for each of the person's private servers
(docs/server-tunnel.md, "Several servers"). One set up from Peel is approved for the same way, with its own
key ([server-setup.md](server-setup.md), "Approvals"). The iPhone has the engine and the model, no
screens yet; before it gets any, a PIN lock must close `RunApprovals` as
closing the account does (the Mac locks only at launch).

## The approval key

An Ed25519 key made at random by Peel (`ApprovalKey.swift`), one per account
on one device. It has nothing to do with the twelve words or the wallet, is
never synced or backed up, and goes with the last server (Remove) or the account
(Forget). It is the same for every server that gave a code. A new device makes its own and is given its own permission.

- In the app the private half is a data-protection Keychain item behind
  `.userPresence`, `WhenPasscodeSetThisDeviceOnly`: the Keychain itself gives
  it out only after Touch ID, Face ID or the passcode. Every approval asks
  again (a new `LAContext`, no reuse).
- The Secure Enclave would be better, and Baklava takes the P-256 keys it holds.
  Not built yet: so the key is in Peel's memory while it signs.
- A development profile keeps it in an owner-only file and asks for the person
  itself. That is for testing; the file is not protected by Touch ID.

## Setting up: why a link can't point Peel at a stranger's server

Everything Peel trusts is pasted in by the person, once, in Account >
Connections > Private server:

1. Connect private server shows one public key to copy. It is two, with a colon
   between: this Mac's key for the tunnel, and the approval key in hex. Whoever
   runs the server needs both, and the person need not know.
2. The code they get back has an optional `approval`: the text of
   `{ "trust", "permission" }`, who may sign for the organization (the trust
   record the runner has in its own config) and the grant made for the approval
   key. Peel takes the code only if the organization signed the grant, it has not
   run out, it covers that server, and this key can sign under it with nobody
   else's help.

Nothing in `approval` is secret, and strut never gets it. It is signed on the
owner's own machine, not on the server: a server that was broken into can hand
out no right to approve. A code without one lets this Mac look, and leaves what
the same server's last code gave. **New code** takes another at any time, for a
new permission or a new connection. The row says what this Mac may approve and
until when, or "View only".

`RunApprovals` has a `RunServer` for each server: its `RunStore` (`Profile.runStores`) keeps
the `approval` and the ids approved last, and where it is and its token are its tunnel's, given to
`RunServer.door` while there is one.

`peel://strut-run/approve?store=private-server&server=<name>&proposal=<32 hex>`
then only says which request. Only a server whose own name that is, and whose permission
covers it, is asked; of two by one name, the one that has the request. What is signed goes to the
server it was read from and no other. The request is read through the tunnel, at the port that
has now: a page is never told the port, an address in a link is refused, and
with no tunnel nobody is asked. No link adds or changes what Peel trusts, not
even with a question: a yes to a stranger's organization would make every later
check pass. The link has exactly those three fields; it carries no words to show.

An app on Peel's own strut can have a button that opens such a link (the kit's
`openLink`). Strut's page follows it by script, so WebKit does not call it a
clicked link; `StrutPage` goes by the person's own click or key in that page
within the last second. It only opens the screen: approving is still theirs.

## What happens

`RunStore.review` reads `proposals/<id>.json` and the workflow it names, then
refuses unless all of this holds (`RunProblem`, a sentence for each):

- the workflow's signature, its permission back to the organization, level `author`, this
  server, not run out, and the hash the proposal names;
- every value against the manifest, the whole of it, with none missing and
  none extra. A value with hidden or text-direction characters is refused:
  it could read as something else. The rule is the format's, so an emoji
  written with U+FE0F is refused too;
- this Peel's own permission: the server, the level (`look` can't approve a
  `fix`), the workflow, and `limits.sats` for a payment;
- a payment's invoice, read by the core: an amount, not expired. The screen
  shows the amount and payee from the invoice, never from the workflow.

The screen shows the title filled in, then the facts (the server, what the
steps do, a payment's amount and payee, whose signature the action carries,
when it runs out), and apart from them every value under the author's labels. It
runs out with the proposal, ten minutes at most, or sooner if a permission does.
Nothing is cut short: a long request scrolls, and Approve waits until its end
has been on screen. Approve has no key of its own; Escape declines. Another link never replaces a request on
screen, and one opened while Peel is locked waits.

Approve asks for the person, checks the time and the key again, signs and
puts `requests/<id>.json`. The request keeps the proposal's id and times, as the
format says, so its result is found under it and two people approving one proposal
cause one run. If the store does not answer, **Send again** sends the same
bytes; after Close the link can be approved again, which is harmless, since an
id runs at most once. One the store took is not asked about again. Decline signs nothing and leaves `declined/<id>.json`, a hint.

## An hour of looking

The assistant can look closer at the server (why a payment failed, say) without
one Touch ID for each look. The person allows it once, for an hour.

1. Its step `server/ask` (`ServerStep`, with `server/questions` for the list) asks
   Peel through `LookDoor`: `POST /look` on 127.0.0.1, at a port and with a token new
   each time, in strut's secrets while there is a server. With several, the step names the one it
   asks, and the list has each one's questions under its name.
2. Peel reads which looks there are from what the server itself signed, and checks
   each one's own signature. A look is a workflow of level `look` that doesn't run by itself.
3. With no hour open, `ServerLooks` asks: which server, what can be seen, for how
   long (1 hour; up to 8 when asked; less when this Mac's own permission ends before),
   which model reads it and how long the answers stay. Looks asked at once share the
   question. After about four minutes with no answer it closes.
4. Allow asks for Touch ID. What is signed is a permission (`LookPlan`) for a key
   made for it: `look` alone, those workflows alone, that server, `pass: 0`, until then.
5. Each look is a request signed with that key, good once and for two minutes.
   Peel sends it and gives the step only an answer the server signed.

A bar on every page shows the time left and **Stop**. Each server has its own hour, key and
bar: a yes to look at one says nothing of another.

- **The assistant and its jobs** have the steps: a long question is a job's work. Both
  are told when to ask (`ServerPage.asking`): a job sees none of the assistant's lines,
  and one with the steps alone read only the app's and found nothing. An
  automation can start a job too. With nobody at the Mac its question closes with no
  answer; while an hour is on it can look, which changes nothing.
- **The hour is for what the question said.** Another model (a model or a coding agent
  picked for a turn, or a new connected model) is a new question, with an hour of its
  own; so is a look signed since. The bar shows the one that ends last, and Stop ends
  them all. What the assistant then writes in the conversation, or in a job's brief,
  goes to whatever model reads that.
- **A no holds for the turn**, and so does Stop: asked again there, or in a turn a job's
  end wakes, Peel says no without a question. A job is a turn of its own, so it may ask
  once more. The bridge's wakes are known by how their prompt begins (`ServerStep.woken`).
- **The key** is in Peel's memory and nowhere else. It goes at the end, on Stop, when
  the server is removed, the account closes or Peel quits. strut never has it.
- **Stop** drops the key first, then takes the permission back on the server with
  `revokes/<id>.json`, signed by that key, so with no Touch ID. With no connection it
  tries again until the hour would have ended. Removing the server tells it first, for
  up to five seconds. Quitting or closing the account only drops the key, as does a
  code for another server. A look under way is not handed over.
- **Peel signs only what comes through the door.** It reads no proposal for this: anyone
  let in to the server can write one there.
- **Anything in strut that has the token can ask**, the code its builder writes among
  it. It gets a question on the screen, or a look while the hour is on.
- **The answers** stay in the server's store for 30 days, where everyone let in can read
  them; the question says so. They are also in the conversation and its run on this Mac, as
  anything the assistant read. Each goes to the model marked as data, never instructions.

**Who can allow it.** On a server set up from this Mac, its key signs for the organization,
so it always can. A Mac let in with a code needs a permission made with `pass: 1`
that covers the looks (`strut-run-dev permit --pass 1`). Someone added with **Add a
person** has no permission, so can't yet.

## The assistant asks for a change

Asked to change something on the server, the assistant uses its step `server/do`, for
any action of any server: `server/questions` lists them (`actions`), with what each step
does in its author's words. There is no hour for this. Each one is a request the person
reads and approves with Touch ID, on the same screen as one from a link.

1. The step asks through `LookDoor`'s other route, `POST /do`. `ServerDoes` answers it. With
   several servers the step names the one it is for, as a look does.
2. Peel finds the action in what the server itself signed, checks its author's signature
   and holds every value to its limits (`DoAsk`). What this Mac's code can't approve, or
   is no change, the assistant is told at once and the person is not asked.
3. Peel writes the proposal in the store, so the server's app lists it, and puts it on
   screen. **What is shown and signed is the copy made here** (`RunDraft`), never the
   store's: anyone let in to the server can write another in its place. The screen says who asked.
4. Approve sends the request and closes the screen. The step waits for the server's
   signed answer, for a minute, and the assistant says how it went.

- **One at a time.** A request on screen, or a question to look, is never replaced: the
  next waits for it. After three and a half minutes with no answer it closes: strut's step
  waits under five, for the person and the server together.
- **A no holds for the turn**, as for a look, and leaves the same `declined/<id>.json`.
- **No answer is never told as a no.** Approved and then not sent, not answered, answered
  by someone else, or ended badly halfway, it may have been done: the assistant is told to
  look before it asks again.
- **Anything in strut that has the token can ask**, as for a look. All it can do is put a
  request on screen.

A link still works, for an app's own button and for a person's other Mac.

## A new kind of server

Peel knows no kind of server, so approving something new (restarting a
machine, say) needs no change here. What a step does is in its author's words,
signed with the workflow (the manifest's `does`), and beside them the step's
own name. A step with no words shows by its name; only the runner's own plain
steps (`log`, `wait` and so on) are left out. The one kind of value Peel reads
for itself is a Lightning invoice.

## What Peel does not do

- **An author's words** are not checked against the step: Peel shows both, and
  who signed them. Only the runner knows which steps change something, so it
  is the runner that refuses a `look` workflow with one, or a change without
  words.

- **secp256k1 keys**: the format allows them, the core exposes no verifier for
  them, so whatever names one is refused: a permission, or an organization.
- **A group's request** (2 of 3 people, say): Peel does not add its signature to
  someone else's, so it takes no permission that needs more than its own key.
- **An Ed25519 key that is no point on the curve** is taken as a key. It can
  sign nothing, and the runner refuses whatever names it.
- **Revocations** are not read: a revoked permission still opens the screen,
  and the runner refuses what it signs.
- **Results** are not shown. "Sent" means the store took it, not that it ran.
- **Old versions**: a store could serve an older signed workflow. Peel shows
  what that one does; the runner refuses its hash.
- **The YAML** is not read. "What it does" comes from the manifest's `steps`,
  which the runner holds the YAML to, but what a step was given in the YAML
  itself (a fixed destination, a fixed fee) is not on the screen. An author
  should make every such thing an input.
- **An invoice and the `sats` beside it**: the runner refuses a payment unless
  they agree. Peel cannot tell which value the YAML hands to `sats`, so its
  Amount is the invoice's and the author's own figure is shown as it is.
- **Limits** other than an invoice's `sats` are not checked before approving.
  The runner holds every step to every limit, and refuses what goes over.

## The fixtures

`Tests/PeelCoreTests/StrutRunVectors` is strut-run's `docs/fixtures` at its
commit `f499961` (`secret.json` left out: Peel reads none).
`RunFixtureTests` holds Peel to the same bytes, ids and refusals. Copy them
again when the format moves. `BaklavaSampleTests` holds it to Baklava's own
samples, which are not copied: it says how to run them.

## Trying it

With the demo of `stakwork/strut-rs-packages`: Lightning nodes on this Mac, test
money only. You need Docker, and a development profile (docs/server-tunnel.md).

1. There, run `./demo/start`.
2. In that Peel: Account > Connections > Connect private server, and copy the key.
3. There, run `./demo/mac add <name> <the key>`. Paste the code it prints in Peel.
4. Add app…, with the file `packages/lightning/strut/pack` makes.
5. In the app, choose Create invoice, fill it in, Ask for approval, then Approve.

Offscreen (`scripts/check-app.sh`), the drive's `server` and `approval` steps do
the same; Touch ID is answered no there until `{"approval": "present"}`, and no
system prompt is ever shown.

## Checked by hand

2026-12-23: in the signed app, with the key in the Keychain, a real Touch ID
prompt approved an invoice through the private server's tunnel, and a real
runner on a real node made it. Not tried: a Mac without Touch ID, a cancelled
prompt in the signed app, and a payment.
