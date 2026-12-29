# Add app

Puts an app someone gave the person, as a file, on Peel's own strut. The file is
a strut package's `.zip`.

**Status (2026-12-25).** Built: from a file, on the Mac, in All apps and in
Private server, which can also get its app from the server (`docs/server-tunnel.md`). A linked Stadeum server's app has a
button of its own ([box-apps.md](box-apps.md), "Run on this Mac"), with the
same panel. Later: from a link or a repository, removing an app that came in a
file, sharing one from Peel.

## What the person does

Add app… picks the file. A panel says what is in it, and they add it or not.
Nothing is installed before that.

## What the panel can promise

A file is not signed. Only strut's catalogs are, with their publisher's key. So:

- **Made by** is the file's own word, and the panel says Peel can't check it.
- **Fingerprint** is strut's digest of the package's files, the same however it
  was zipped. It proves the file is unchanged only when compared with one the
  maker gave some other way. `packages/lightning/strut/pack` in strut-run
  prints it in the same form.
- **Can use** is what strut holds the package's steps to: the secrets it
  declares, and what else it requires. A file that needs other packages is
  refused: strut would install those too, and the panel would not have shown
  what they can use.
- What is added is the bytes that were read, not the file read again.
- A private server's app must have the fingerprint its code names, and the panel says
  it does.
- An app reaches one private server at a time. Added at another than its own, the panel says
  which it stops working with (docs/server-tunnel.md, "Several servers").

## Replacing

strut installs no other version over one that is there, so Peel removes the old
one and then installs the new. Removing an app deletes what it saved, and the
panel says so first. If the new one fails, the old one is put back, without
what it saved. What counts is what strut has in the end, so a slow install or a
lost answer is no failure, and while strut does not say, nothing is put back. One that was changed here, or that a subscription or a
repository keeps, is not replaced, nor one with a page strut can't tell was
edited. strut never changes the text of a page an app brought, so a person's own words
go on a page under it. strut would then remove the rest of the app and take no newer one,
so Peel looks first, and removes nothing while there is one (`PagesUnder`). If Peel quits in between, neither is there: add the file again.

## Where it is

`AppPackage` (what strut's preview says, `readApp`, `addApp`), the Mac's
`AppModel+AddApp` and `AddAppButton`, `AppPackageTests`.
