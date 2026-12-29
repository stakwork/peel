# The Mac download

Peel for Mac outside the App Store: the Release build signed for Developer ID,
notarized, and run without the App Sandbox. TestFlight and the App Store
require the sandbox, and inside it Peel's strut cannot see the person's own
tools: its login-shell PATH lookup (`BundledStrut.loginShellPath`) reads none
of their files, and the coding agents' sign-ins (Claude Code's and Codex's,
in the home folder and the Keychain) are out of reach, so Jamie lists no
coding agents. The download runs as `scripts/run-app.sh` builds do, and Jamie
offers the agents installed on the Mac.

Download: <https://github.com/stakwork/peel/releases/latest/download/Peel.dmg>.
Open it and drag Peel into Applications.

The download build is the one whose Info.plist has `PeelUpdateFeed`
(`MacUpdate.feed`, which also requires that the process lacks the sandbox
entitlement). Only it copies data out of the sandbox and updates itself.

## Replacing TestFlight Peel

The download is the same app as TestFlight's (`com.sphinx.peel`): dragged into
Applications it replaces it, and the two share the Keychain group, so the
account opens without its words. They do not share folders: a sandboxed Peel
keeps everything in `~/Library/Containers/com.sphinx.peel/Data`. So the
download's first launch, before anything else, copies what is there
(`SandboxedData`): its settings first, then Peel's folder whole (profiles,
strut, the bridge, diagnostics; cloned on APFS, renamed into place once
complete and marked as brought out), then, where nothing of theirs is
outside yet, Talk's sessions and the web pane's stores. A sandboxed WebKit
keeps its stores at the container's `Library/WebKit`; outside the sandbox
they are under `Library/WebKit/<bundle ID>`. This is done once. The container
is left as it was, so a TestFlight build that comes back opens on its own
(older) data; its database stays there until the container is removed.

Without that copy the download would find the account's words in the Keychain
with no database beside them, and Peel's launch would wipe them, as it does
what a deleted app left (`FreshInstall`). So the launch stops with an alert,
copying nothing, whenever the copy cannot be made safely:

- anything in the container it cannot read, other than what is not there (a
  refused read must not pass for "nothing to bring out");
- another Peel with this bundle ID running (TestFlight's, mid-write): quit it
  and open Peel again;
- `~/Library/Application Support/Peel` already holding another build's data,
  one built from this repository (`run-app.sh`, Xcode Debug). Signed with the
  team, such a build has the same bundle ID and Keychain group as the
  download, so it is the same account's data, from another build and maybe
  older; the download does not pick between the two. Moving that folder
  aside (`mv ~/Library/Application\ Support/Peel …/Peel-debug-backup`) lets
  the download bring TestFlight's out. From then on Xcode Debug builds and
  the download open the same folder: never both at once. (First seen on
  2026-12-18, on a Mac that had run Debug builds.) The alert offers the same:
  **Use TestFlight data** moves the folder aside (`Peel.backup-<time>`) and
  brings TestFlight's out; **Sign up or restore** moves it aside and starts
  with no account, removing the shared Keychain's words and other keys, which
  the alert says, since without the words written down that account is lost.
  Where TestFlight left no account and the shared Keychain has words, they
  can only be the folder's, so nothing is asked and the download opens it. A
  build with a Keychain of its own (`run-app.sh`) whose folder was moved
  aside keeps its words when it opens next. Before opening it, quit Peel,
  move the new `Peel` folder out of the way and rename the backup to `Peel`:
  then it is as it was. Opened sooner, it uses whatever is in `Peel`.

TestFlight installs its app owned by the system, so Finder cannot drag the
download over it ("some items had to be skipped"): move TestFlight's Peel to
the Trash first (Finder asks for the Mac's password), then drag the
download in. The data and the words stay where they are.

### TestFlight Peel after the download

A sandboxed Peel cannot see the download's folder, so on a Mac where the
download holds the account, TestFlight Peel would find the shared words with
nothing in its own container and `FreshInstall` would wipe them as a new
install's; or, where TestFlight puts its build back over the download, it
would open its older copy of the account. The shared Keychain group is the one
thing both see, so the download marks the account it holds there
(`Profile.heldOutsideSandbox`, written each time the account opens), and a
sandboxed Peel checks for that mark before anything else
(`SandboxedData.heldOutside`): with it, it stops with "Peel is set up outside
the App Store on this Mac" and a Download button for the disk image
(`PeelDownload`), deleting and opening nothing. Erasing the account in the
download removes the mark (after the words), and with it the stop. Only
sandboxed builds that carry this check stop; they ship from the same run as
the download, and TestFlight installs its latest build.

Turn off automatic updates for Peel in TestFlight, or stop testing it there:
TestFlight may put its sandboxed build back. Not yet checked.

## Updates

TestFlight updates its builds; the download updates itself (`MacUpdater`,
`MacUpdate`). At launch, once a day, and from Peel > Check for Updates…, it
reads the latest release's `latest.json` (`{ build, zip, dmg }`). Both files
it names must be this repository's release assets (`https`, the feed's host,
`<repo>/releases/download/`). With a newer build it downloads the zip,
unpacks it, and checks that it is a folder holding `com.sphinx.peel` at that
build, notarized, whose signature, nested code included, satisfies this
Peel's own designated requirement (the same team and bundle ID). Then it asks
to restart: a shell waits for Peel to quit, moves the old app aside, moves the
new one in, and checks it again in place with `codesign --verify --strict
--deep` against the same requirement; if the move or the check fails, the old
app is put back. Where Peel cannot replace itself (run from the disk image,
moved by App Translocation, or where the person cannot write) it offers the
disk image instead.

## How it is built

Its own workflow, `.github/workflows/mac-download.yml` ("Mac dmg download" in
the Actions tab), builds it from the branch it runs on. TestFlight's workflow
(docs/testflight.md) uploads only the iPhone app now. The two share a
concurrency group. The download takes the higher of its branch's and `main`'s
Mac build number, plus one.

1. `xcodebuild archive` of the Release with `-xcconfig
   Apps/Config/DeveloperID.xcconfig`: `Peel.entitlements` (no sandbox),
   strut's Node and the bridge signed without the sandbox's entitlements, and
   the update feed. The xcconfig reaches every target, so it sets only
   settings the Mac app alone reads (`PEEL_MAC_ENTITLEMENTS` is the Release's
   `CODE_SIGN_ENTITLEMENTS`).
2. `xcodebuild -exportArchive` with `Apps/Config/ExportOptions-DeveloperID.plist`
   (`developer-id`, automatic signing, the App Store Connect key).
3. `notarytool` with the same key, `stapler`, and a check with `spctl`.
4. `Peel.zip` (what an update unpacks), `Peel.dmg` and `latest.json`: uploaded
   as the run's artifact `download-mac`, then published as the GitHub Release
   `mac-<build>`, marked as a pre-release, and the build number is committed to
   the branch the run started from. Pre-releases can be downloaded and tested
   without triggering automatic updates; promoting a release to `latest`
   manually updates `.../releases/latest/download/Peel.dmg` and rolls the build
   out to every installed download.

### Signing

The App Store Connect key may not use Apple's cloud-managed Developer ID
certificate (the first run's export: "Cloud signing permission error", "No
signing certificate \"Developer ID Application\" found"). So the team's
Account Holder, the only role that may, creates a "Developer ID Application"
certificate (Xcode > Settings > Accounts > Manage Certificates, or
Certificates, Identifiers & Profiles), exports it with its private key from
Keychain Access as a `.p12`, and it goes into two repository secrets apart
from TestFlight's: `DEVELOPER_ID_P12` (the `.p12`, base64) and
`DEVELOPER_ID_PASSWORD`. Without them the workflow stops at its Signing step,
before the archive. The key may not make the Developer ID provisioning profile
either, so the Account Holder also creates one (Profiles, +, Distribution >
Developer ID, the App ID `com.sphinx.peel`, that certificate), and it goes
into `DEVELOPER_ID_PROFILE` (the `.provisionprofile`, base64). The export signs
by hand with the two (`signingStyle` manual). Both last until the certificate
expires, five years after it was made; a new certificate needs a new profile.

The archive job installs and builds third-party code (strut's `yarn install`,
the bridge's Cargo build) in the job that holds the signing identity and the
App Store Connect key, as it did before the download. A Developer ID identity
there raises what a compromised dependency could do: sign and notarize its
own Peel. Moving the staging into a job without secrets is not done yet.

## Not yet checked

A notarized build opened from Finder on a Mac with TestFlight Peel: that the
account opens with its chats, that Jamie lists Claude Code and Codex and a
turn on one runs, and that the next build updates it. Also that nothing Peel
or its strut stored names the container's path.
