# Authenticator

Peel keeps two-factor (TOTP) codes for the person, under You › Security on
the iPhone and in the left rail on the Mac. Android has the same feature
(stakwork/peel-android, `docs/phases/66-authenticator.md`), and the two
read each other's synced items byte for byte
(`Tests/PeelCoreTests/AuthenticatorVectors/vectors.json`).

## Who can read the codes

The recovery words unlock everything, the codes included. Each entry syncs
as a `peel.totp` item in the preferences file, sealed with AES-256-GCM under
a key derived from `Engine.seed` (HKDF-SHA256, info
`"peel authenticator vault v1"`). That is what lets a restore from the words
bring the codes back on a new device, and it also means anyone holding the
words can read every 2FA secret saved in Peel. For an account guarded by
Peel's codes, the words are then both the password-equivalent and the second
factor.

This is a deliberate trade-off for phase 1, and it needs product sign-off
before release. The delete warning reminds the person to keep their previous
authenticator running in parallel, and that is the advice for anything
critical: keep a second factor that does not live behind the same words.

On the device the entries live only in the Keychain
(`dev.peel.authenticator`, `WhenUnlockedThisDeviceOnly`, never iCloud),
never in SQLite, and they are wiped with the account (`Profile.delete()`).
The screen opens after a fresh Face ID, Touch ID or passcode check. That
check is in the app, not on the Keychain item.

## Adding an account

An account the person scans, types or pastes is saved at once. The
confirmation sheet shows only for a link opened from outside Peel and for a
name that clashes with a saved account (Keep both or Replace). Replace asks
first, since it removes the old key on every device. A lock while the sheet
is open puts the account back for the next unlock; leaving Authenticator
drops it.

## Sync rules

Per entry id, the newer `date` wins and a tie keeps the remote copy. A
deletion syncs as a tombstone that carries no secret. An item that does not
open (a wrong key, tampering, a date no `Int64` holds) is skipped, and the
rest of the sync goes on. A local entry missing from the file is uploaded
again, so a client that drops unknown keys loses nothing for good.
