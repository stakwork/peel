# A linked box's apps in Apps

> **Hive is gone from Peel (2026-12-07).** Peel no longer pairs with Hive,
> calls through it or links tribes through it; it links only to Stadeum
> servers, through their Jamie app ([box-link.md](box-link.md)). Where this
> file describes Hive (its pairing, its workspaces as peers, call tickets,
> tribe links), that is the record of what was built: none of it is in
> Peel.

Status (2026-11-30): **built** on the Mac and the iPhone; the plan is
stakwork/peel#638. Evan took every default below (D1–D6) and ruled that
the word "box" never appears in what a person reads: the general word is
Stadeum (as in Stadeum servers), and a server's own name is its short
name. Built in stakwork/peel#642; Android, work item 2, is
stakwork/peel-android#158.

## Built

- **PeelCore.** `WorkspaceApp.box`, `isOwn` (in place of each `peer ==
  nil` that meant the person's own: `builtIn`, `waiting`, `hasVersions`,
  `ownFirst`, `sources`), `id(box:name:)` (`box:<box>#<name>`),
  `listing(_:box:)` (every entry but `strut/views`, none built in);
  `BoxClient.apps` (`GET /apps` as the member, the read `accepts` makes:
  401 `TokenRefused`, any other refusal `AppsReadFailure`).
- **PeelUI.** `Boxes.apps`, `unreadApps`, `listedApps`, `app(on:name:)`,
  `readApps` (as the member through `asMember`; on linking too) and
  `page(of:app:title:)` (throws why; the token checked first, as Open);
  a box forgotten, let go or closed takes its apps (`forgetReads`).
  `AppModel.apps` (`stadeum.apps` and the boxes', `ownFirst`) is what
  Favorites, Recent and both apps' lists read; `Destination.boxApp` and
  `Destination.showing(_:)`, the one way a listed app becomes a
  destination; `noteOpenedApp(_:)` by key.
- **Mac.** `BoxAppView` (title, caption, star, Reload over `BoxPageView`'s web
  view, kept alive in `AppModel.appPages` across section switches;
  a page that fails says "<app> didn't load."); All apps, Apps' column and
  `MainView` on `AppModel.apps`; `refreshApps` reads the boxes first, never
  waiting on Peel's strut; the rail reads again when the boxes change.
- **iPhone.** Apps lists the boxes' apps with the workspaces', reads both
  on opening, Refresh and a pull, and opens a box's in Apps' stack as a
  workspace's opens (`router.openInApps`), its wallet `org:box:<url>`; one
  that does not open says why ("Couldn't open it").
- Opening uses `StrutUI.page` directly, not stakwork/peel#637's
  `OrgPageRequest.showing(_:title:)`, so it needs nothing unmerged.

## Checked

- `BoxesTests.aBoxsAppsAreListedAndOpenedAsItsMember` (a stand-in box:
  listed as the member after a 401 renewed once, an unpinned app kept,
  `strut/views` dropped, the page's address and bearer, a 503 kept and
  named, a 403 none, Forget) and
  `OrgPageRulesTests.aServersAppIsNeitherYoursNorAWorkspaces`.
- The Mac offscreen (`scripts/check-app.sh`, a development profile, a
  stand-in box on 127.0.0.1): link, All apps listed the box's two apps
  under its name, the canvas opened, starred into Favorites, Forget took
  it out and the page said it is no longer listed. The box saw `POST
  /people/link`, `GET /apps` as the member, then `GET
  /?app=canvas&solo=1` with the bearer; the token never in an address.
  The snapshot leaves web views blank, so the page itself was not seen.
  Idle on the open app: 0% CPU.
- The iPhone app builds for the simulator; it was not run on a device.

## Run on this Mac

Built 2026-12-24. A linked server's app can run on the Mac instead: with the
person's own coding agents and files, to change it and publish the change
(below), and, for one that keeps its data there, with the same data as
everyone else.

- **Which apps.** Any published on that server (since 2026-12-30), so one in a
  package. One whose `app.yaml` says `data: { shared: true }`, which the
  server's `GET /apps` marks `shared: true` (strut#1491), keeps its data there.
  Any other starts empty here, and the panel says so.
- **The button** is in the app's header on the Mac, while Peel's own strut runs
  and has that server as a peer (`offersToRunHere`). Its panel shows the
  version, the server, the package and what the app can use; Add adds it and
  opens the copy. A server that sends another package than the one picked is
  refused.
- **Adding** follows the app's package on that server: the server's catalog
  names the latest (`main`), Peel reads it as the member to show it
  (`Boxes.package`), and Peel's strut follows it there
  (`AutomationsClient.addApp(_:from:)`, a subscription through the peer). An
  app not in a published package says so. One strut can't add leaves nothing.
- **Updates install by themselves** (strut looks every ten minutes), and may
  use more than the panel listed. So whoever may publish on that server puts
  code on this Mac: the panel says so. An update can also bring a package it
  requires, in place of one of that name here; Add refuses an app that needs
  another package, an update does not (strut's to hold).
- **The data** stays on the server: Peel's strut runs with
  `STRUT_SHARED_DATA=home` (`BundledStrut.environment`, and Peel Home's
  `docker-compose.yml`), and makes the app's reads and writes there with the
  link's token, as the member (strut's `docs/apps.md`, "Shared data").
- **One row** for one that shares its data (any other is two, the server's with
  its tag, each with its own data). Apps lists the Mac's copy and not the
  server's (`AppModel.apps`, `copy(of:)`); its star and its place in Recent go with it (`moveToCopies`,
  after each read, so also when the agent added it). While Peel's strut is not
  up, the server's is listed, with the same data.
- **Remove from this Mac**, in the copy's ••• menu, puts the server's back.
  Nothing saved is lost, except in one that keeps its data here: it says so. It takes the whole package: another app in it that
  keeps its data here is named. Refused while the app was changed here.
- **Unlinking the server** takes an app that shares its data off this Mac: it reaches nothing
  without the link, and another server linked later could come to have its id
  (`syncPeers`). Links Peel can't read are not unlinked servers.
- **The wallet** names the server on its connect sheet, not "Yours", and what
  the app could spend goes with Remove.

Not built: a list of what a server has that is not running there; the same on
the iPhone, which has no strut and opens the server's.

Checked 2026-12-24 in the app, offscreen, on a development profile linked to a
strut on this Mac: the panel, the copy opened, a row its page saved was in the
server's database under the member's name, one row in Apps, no button on an
ordinary app, an app not published, Remove, the row still there
(`ServerAppsTests`, `BoxesTests`; strut's `src/apps/shared-data.test.ts`).

## Publish

Built 2026-12-30, the reverse of Run on this Mac. An app made on this Mac goes
to a linked server, for everyone there, in one act. strut does it
(`GET` and `POST /apps/:name/publish`, strut's `docs/packages.md`, "An app
published to a linked server"); Peel has the button.

- **The button** is in the header of the person's own app, while Peel's strut
  has a linked server (`publishServers`). Not on one strut ships, nor one
  installed from a store or a file. Its panel names the app and the server
  (a choice when there are several), and says whether everyone there has it at
  once (the person is an admin there) or once an admin accepts it. A server
  that takes none says why, and there is no Publish.
- **The person's copy becomes the server's copy.** One app on this Mac, with
  its versions, chats, runs and what it saved, under the server's name for it.
  Peel moves its star, its place in Recent and its open page (`publishApp`,
  `move(_:to:)`); what it could spend is asked again. Links to its old name
  still open it: strut finds it.
- **Publish changes** shows in the button's place while the app here differs
  from the one there (read when the app opens, on a new version and on
  Reload), whoever made it first: a teammate who runs it on their Mac
  publishes the same way. Everyone else's copy takes it within ten minutes.
  Waiting for an admin shows while one there has not accepted it.
- **Two people changing it at once** are not merged: the first wins, the
  other's change stays in the app's versions.
- **What was saved in it** stays on this Mac, unless the app shares its data:
  then it is the server's from now on, and starts empty.
- **Jamie** can publish too, on a card (`package/commit { app, to }`).
- The server needs a strut with this too. An older one says it needs an update.

## Why

Paul starred the infinite canvas app in Peel. It shows `@hive` because it
is the Hive workspace's copy, and it saves to that workspace's database.
He wants the copy on the box he is linked to (peel.stakwork.ai), and Peel
gives him no way to star it: Apps lists only the apps on Peel's own strut
and those each Hive workspace pinned (`AppModel.refreshApps` →
`AutomationsClient.pinnedApps(of:)` for each workspace in `Stadeum.live`;
`WorkspaceApp.pinned(on:)` on the iPhone). A box's apps open only from its
own page (Connections › Stadeum servers › Open).

This plan lists each linked box's apps in Apps beside Hive's, to star (Mac),
find in Recent (Mac, iPhone), pin (Android) and open, on all three. It keeps
[box-link.md](box-link.md)'s ruling: **a box is not a Hive org.** Nothing
here puts a box in `Stadeum.live` or `Stadeum.apps`, which Hive's calls,
tribe Jamie links, Talk and the Mac's strut peers read. A box stays beside
Stadeum, in `Boxes`.

Out of scope: moving an app's existing data from a Hive workspace to a box.

## What strut gives: no strut change

- **The list.** `GET <box>/apps` with the person token, the read Peel
  already makes before Open (`BoxClient.accepts`):
  `{ apps: [{ name, activeVersion, title, description?, icon?, publisher?, pinned?, live?, warnings?, … }] }`
  (strut's specs/API.md, the apps table). Admin-only apps are already left
  out for anything short of full scope (`GET /apps` in strut's
  `createStrut.ts`). `pinned: true` marks an app pinned as a tab, which a
  portal's sidebar (Hive's) shows. Strut reads no query on this route:
  the `?pinned=1` Peel sends a workspace is filtered by Peel, not strut.
- **The box's own list.** A member's page on the box lists every one of
  those apps but `strut/views`, the assistant first, then the pinned ones,
  then by title (`memberApps`, strut's `web/src/page.ts`).
- **Opening.** `<box>/?app=<name>&solo=1` (`StrutUI.page(on:"app",…)`),
  the token as the first request's bearer and handed to
  `sessionStorage["strut/apiKey"]` before the page's script
  (`OrgPageRequest.handOver`). The app's calls run as the person (`POST
  /mcp`, `step_run`), as they do from Open today.

## What Apps lists

- **Every app the box lists to its member** but `strut/views`: the box's
  own member page's list, not only the ones pinned as tabs (D1). Read as
  the member (`Boxes.asMember`: a 401 renewed once), parsed by the same
  `WorkspaceApp` reader (names checked by `isAppName`, words cleaned by
  `TextLine.clean`), at most 4 MB.
- **A box's app is a `WorkspaceApp` with `box` set** to its `BoxLink.url`
  and `peer` nil. A new `isOwn` (`peer == nil && box == nil`) takes the
  place of each `peer == nil` that means the person's own, in
  `WorkspaceApps.swift` (`builtIn`, `waiting`, `hasVersions`, `ownFirst`)
  and `WorkspaceApp.sources`. Its `listing(_:box:)` keeps every entry,
  marks none built in, and drops `strut/views`.
- **Told apart by its source.** A workspace's reads `@hive`; a box's reads
  the box's short name with no `@` (`BoxLink.title`: "peel" for
  peel.stakwork.ai), its host as the help text (D2). The source shows where
  it does today: the card's caption and the source choice once apps come
  from more than one place, and the iPhone's row with several sources. So
  Paul sees "Infinite Canvas · @hive" and "Infinite Canvas · peel", each
  under its own source. Both stay listed (D6).
- **Order:** Yours, Built-in, each workspace A–Z, then each box A–Z, each
  source's apps by title.
- **Where it lives:** `Boxes.apps` (by box address) and
  `Boxes.unreadApps`, beside `places` and `calls`, in memory only.
  `AppModel.apps`, the workspaces' and the boxes' together, is what All
  apps, Apps' column (Favorites, Recent, the count), the iPhone's Apps and
  the destination's lookup read, in place of `stadeum.apps`.
- **When it is read:** whenever the workspaces' apps are (Apps opening,
  Refresh, pull to refresh), and when a box is linked. A box is read
  directly, so its read never waits on Peel's own strut: with Peel Home
  moved, or strut starting again, a box's apps still list.

## Starring and pinning

- **The key** is `WorkspaceApp.id`: for a box's app `box:<box url>#<name>`.
  No workspace's `@<peer>/<name>` or own `<name>` can be one (strut's app
  names have no `:` or `#`), and no two boxes' apps share one (a box's
  address has no `#`).
- **Kept where today's are**, in the account's sidebar layout: the Mac's
  Favorites (`Layout.pinnedApps`, the star) and Recent
  (`Layout.recentApps`) on the Mac and the iPhone. The iPhone stars nothing
  (Tom, 2026-11-27), so a box's app is in its Recent once opened. Android
  pins under Chats' Apps row (`SidebarLayout`), with the same key.
- **No kept record** (`PinnedAppRecord`) for a box's app (D3): records show
  a workspace's starred apps at launch because those are read through Peel's
  strut, which starts slowly; a box answers directly, and its starred apps
  show once it does.
- **A box forgotten or let go**: its apps leave Favorites and Recent; their
  keys stay, as a workspace's do after Disconnect, so the same box linked
  again shows them again.

## Opening

The box's own strut UI showing the app alone, as the member, the token
never in an address: Open's and stakwork/peel#637's path (`Boxes.page(of:)`: the token
checked with `GET /apps`, a 401 renewed once).

- **Mac.** A new destination, `.boxApp(box: URL, name: String)`, so
  `.app(peer:name:)` and what reads it (Peel's strut's page, versions, the
  app wallet, Share) never sees a box. One helper makes the destination
  from a listed app (a card, a column row, Return, ⌘2's return to the last
  app), so no caller builds `.app(peer: nil, …)` for a box's. The detail
  column shows `BoxAppView`: `DetailHeader` with the title, the box's
  name, the star and Reload, over `BoxPageView` (the box page the call
  window already shows: a store that keeps nothing, the token handed over,
  `StrutPage.policy` on the box's `serves`, a link out only on the
  person's click, another of the box's apps in place, no download, camera
  or microphone) loading `StrutUI.page(on: <box home>, "app", name)`
  (stakwork/peel#637's `OrgPageRequest.showing(_:title:)` if it has merged, else those
  three lines). No version chip, Share, own window or kept page (D4). No
  app wallet: on the Mac it is for Peel's own strut's pages (box-link.md,
  "Decided").
- **iPhone.** A tap opens `OrgPageSheet` with the same request, as You ›
  Stadeum servers › a box does; its wallet keyed `org:box:<url>` as there.
  The tap goes to `Boxes`, never `Stadeum.opening(_:)`, which would answer
  `.onMac` for an app with no peer.
- **Android.** The same through `BoxesModel.page(box)` and
  `OrgPageRequest.alone("app", name, title)` (stakwork/peel-android#157), or `StrutUI.page`
  directly if that has not merged.

## A box that is down, refuses the token, or is forgotten

| What happens | What Apps does |
|---|---|
| No answer, a timeout, a 5xx | What it listed this session stays. The iPhone's and Android's note names it beside the workspaces ("Couldn't read peel just now. Pull to try again."). Open says why, as Open does today. |
| 401 | Renewed once (`asMember`) and read again. A box whose renewal says the link is gone, or that still refuses, is let go and said once (`Boxes.notice`, as today); its apps go. |
| Any other refusal (403, 404) | None listed for it, as for a workspace that lost access. |
| Forgotten (Forget, or the account closed) | Its apps go at once. On the Mac a page open from it shows "This app is no longer listed."; on the iPhone and Android the sheet closes (`Boxes.shows`). |
| iPhone locked | Boxes close with the lock, as today; read again at unlock. |

## The three apps

| | Mac | iPhone | Android |
|---|---|---|---|
| Listed | All apps and its source choice | Apps | Apps |
| Source | the box's short name | the same | the same |
| Keep | Favorites (star), Recent | Recent | Chats' Apps row (pin) |
| Opens | the detail column | `OrgPageSheet` | `OrgPageScreen` |
| App wallet | none | `org:box:<url>` | as its box's Open |

No new words: the box's name is the source, and the notes, empty states
and confirms are the ones workspaces already use. Never "box" in them
(Evan, 2026-11-30): where a general word is needed it is Stadeum.

## Work items

Separate PRs, none stacked: each starts from its repo's `main`. No strut
PR.

1. **peel: a box's apps in Apps, Mac and iPhone** (one PR; the model is
   shared, the iPhone's part is its rows and a tap, D5). PeelCore:
   `WorkspaceApp.box`, `isOwn`, `listing(_:box:)`, the key. PeelUI:
   `Boxes.readApps` (as the member), `Boxes.apps` and `unreadApps`,
   `AppModel.apps`, `.boxApp`. Mac: `BoxAppView`; All apps, Apps' column,
   Favorites and Recent on `AppModel.apps`. iPhone: Apps' rows and the tap.
   Tests: `BoxesTests` on a stand-in box (listed as the member, libraries
   left out, unpinned apps kept, a 401 renewed once, a box let go or
   forgotten takes its apps); `WorkspaceApp` keys never shared with a
   workspace's or the person's own, `isOwn`. Checked with
   `scripts/check-app.sh` against a local strut: link, All apps, star, open
   a box's app, Forget. Risk: high (a token sent to a server, a server's
   JSON). Updates box-link.md's "Decided" (Peel now lists a box's apps; a
   box is still not in `Stadeum.live`), `AGENTS.md` and this file.
2. **peel-android: a box's apps in Apps** (its own phase file, the next
   free number after stakwork/peel-android#157's `58-box-tribe-cards.md`). Independent of 1:
   starts from peel-android's `main` and matches 1's key, source and
   order. `BoxesModel` reads each box as the member (`asMember`);
   `AppsListing` and `AppsOpenDecision` take the boxes' apps; Chats'
   Apps row pins them; a tap opens `OrgPageScreen`. JVM tests for the
   listing, the key and the decisions, as `AppsListingTest` and
   `BoxesTest` do now.

Not in this plan: a box's app through Peel's own strut, its versions,
Share links for it, its own window on the Mac.

## Decided (Evan, 2026-11-30: the defaults, in bold)

- **D1. Which of a box's apps.** **Every app the box lists to its member
  but `strut/views`, as the box's own member page does.** Or only those
  pinned as tabs, as for a Hive workspace (then the box's admin must pin
  the canvas for Paul to see it).
- **D2. A box's source.** **Its short name, `peel`** (`BoxLink.title`, what
  Stadeum servers and the tribe cards call it). Or its host,
  `peel.stakwork.ai`.
- **D3. Starred box apps at launch.** **No kept record: they show once the
  box answers.** Or kept records, as a workspace's.
- **D4. The Mac's page for a box's app.** **Title, box, star and Reload;
  the page made again each time it is shown** (the app's data is on the
  box). Or the workspaces' extras: kept pages, its own window.
- **D5. Mac and iPhone.** **One PR.** Or two, the iPhone's after the Mac's
  merges.
- **D6. The same app on Hive and on a box.** **Both listed, each under its
  source;** the person stars the one they want. Or one hidden behind the
  other.
