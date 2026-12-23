# Approving a server's requests (strut-run)

strut-run runs signed workflows on a server. A person approves each action by
signing that exact request; an agent may only look. Peel is where the person
signs: a page can ask for an approval, but it can neither show one nor give
one. What is signed is Baklava (`stakwork/baklava`), a format for signed
permission that knows no app; strut-run adds its own terms and actions
(`docs/FORMATS.md` in its repo). This is what Peel does with them.

Built for the Mac, on a branch. The iPhone has the engine and the model, no
screens yet; before it gets any, a PIN lock must close `RunApprovals` as
closing the account does (the Mac locks only at launch).

## The approval key

An Ed25519 key made at random by Peel (`ApprovalKey.swift`), one per account
on one device. It has nothing to do with the twelve words or the wallet, is
never synced or backed up, and goes with the account (Forget). A new device
makes its own and is given its own permission.

- In the app the private half is a data-protection Keychain item behind
  `.userPresence`, `WhenPasscodeSetThisDeviceOnly`: the Keychain itself gives
  it out only after Touch ID, Face ID or the passcode. Every approval asks
  again (a new `LAContext`, no reuse).
- The Secure Enclave would be better, and Baklava takes the P-256 keys it holds.
  Not built yet: so the key is in Peel's memory while it signs.
- A development profile keeps it in an owner-only file and asks for the person
  itself. That is for testing; the file is not protected by Touch ID.

## Setting up: why a link can't point Peel at a stranger's store

Everything Peel trusts is pasted in by the person, in Account > Approvals:

1. Create the approval key and give its public half to whoever runs the server.
2. **Add a server**: `{ "store", "token", "trust" }`, the store's address
   and token, and who may sign for the organization there (the trust record
   the runner has in its own config). The store must be https; a development
   profile also takes this machine over http.
   For the private server Peel already has a connection to
   (docs/server-tunnel.md) it is `{ "trust", "permission" }` in one: nothing in
   it is secret, and there is no step 3.
3. **Add permission**: the grant made for the approval key. Peel keeps it only
   if the organization signed it, it has not run out and this key can sign
   under it with nobody else's help.

`peel://strut-run/approve?store=<url>&server=<name>&proposal=<32 hex>` then
only *picks* one of those stores. `store=private-server` picks the private
server, asked through its tunnel at the port that has now: a page is never told
the port, and with no tunnel nobody is asked. A link to any other is refused before Peel
contacts anything, and there is no link that adds or changes one, not even
with a question: a yes to a stranger's organization would make every later check
pass. The link has exactly those three fields; it carries no words to show.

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
commit `9ce1063` (`secret.json` and `runner.json` left out: Peel reads neither).
`RunFixtureTests` holds Peel to the same bytes, ids and refusals. Copy them
again when the format moves. `BaklavaSampleTests` holds it to Baklava's own
samples, which are not copied: it says how to run them.

## Trying it

With strut-run's own demo: a Lightning node on this Mac, test money only. You
need Docker, and the test account `strutrun` ("First time on a Mac" below).

1. In strut-run, run `./demo/start`. Open the app address it prints, all of it.
2. In Peel's checkout, run `open -n .build/PeelApprovals.app --args -profile strutrun`.
   This is a Peel of its own, beside the one you use.
3. In that Peel, click your picture at the bottom left, then Approvals. Click
   Create, then Copy. (It may offer dictation: "Not now".)
4. In strut-run, run `./demo/peel <the key you copied>`. It prints two long lines.
5. In Peel, click Add under "Servers you approve for" and paste the first line.
   Then click Add permission and paste the second.
6. In the app, choose Create invoice, fill it in and click "Ask for approval".
   Don't click "Open signer": that is the stand-in Peel replaces.
7. In strut-run, run `./demo/peel links` and copy the `peel://` link.
8. In Peel's checkout, run `open -a "$PWD/.build/PeelApprovals.app" '<the link>'`.
   Without `-a` the link goes to the Peel you use every day.
9. Read it, click Approve and use Touch ID. The app then shows it ran.

A request lasts ten minutes; ask again if it ran out. The permission lasts 7
days. After `docker compose down -v` the demo has new keys: in Peel, Remove the
server and do steps 4 and 5 again.

**First time on a Mac.** `scripts/try-approvals.sh` builds the app. The account
needs no server: `peel --profile strutrun --server 127.0.0.1:9 --tribe-host
127.0.0.1:9 init`, stopped once it says "connecting".

**Without the demo**, `scripts/strut-run-demo.py <key>` takes the place of steps
1, 4, 6 and 7: a stand-in store with published test keys. It prints what to
paste and five links, says whether what Peel sent is signed right, and runs
nothing. One of the links makes you read to the end first, and two Peel must refuse.

Offscreen (`scripts/check-app.sh`), the drive's `approval` steps do the same;
Touch ID is answered no there until `{"approval": "present"}`, and no system
prompt is ever shown.

## Checked by hand

2026-12-23: in the signed app, with the key in the Keychain, a real Touch ID
prompt approved an invoice through the private server's tunnel, and a real
runner on a real node made it. Not tried: a Mac without Touch ID, a cancelled
prompt in the signed app, and a payment.
