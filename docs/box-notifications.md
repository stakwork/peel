# Notifications from a Stadeum server

Status (2026-12-31): **built** on the iPhone. Android and the Mac have none.

A linked server can send notifications to the phone, with Peel closed. What a
person is told about is their own choice, made on the server: in its Alerts app,
which opens in Peel like its other apps. Peel has one switch for each server,
"Notifications", under its name in You › Stadeum servers. It is off at first, and
shown only for a server that has the Alerts app.

## Built

- **The server** has the package `stadeum/notifications`. Its workflow `phone`
  adds a phone to the person who runs it, or takes it away. It sends ordinary
  visible notifications through its own `push-send`, so nothing in Peel has to
  run for one to show, and the notification extension is skipped.
- **PeelCore.** `BoxClient.setNotifications(_:for:as:)` runs `phone` as the member
  with the link's token and waits for its end. `BoxPhone` is the APNs token, the
  bundle ID and which of Apple's gateways the token is for: a push for another
  app's ID, or through the other gateway, never arrives. `BoxLink.phone`, what the
  server was told, is kept with the link, so it can be taken off again without Apple.
- **PeelUI.** `Boxes.setNotify` turns them on or off. On goes back only when the
  server says no: after a lost answer it may have the phone, so the switch stays on
  and the server is told again. Off is kept once the server has it, or has no such
  package. `registerPhone` tells every server that notifies this phone about it again
  when the account opens, and when Apple gives another token. Forget, and forgetting
  the account, also while Peel is locked, take the phone off, as far as the server
  answers.
  `Boxes.phone` is the platform's: nil on the Mac, so it shows no switch.
- **iPhone.** `PushCoordinator` answers `Boxes.phone`. Turning a switch on is what
  asks to allow notifications.

This is apart from the pushes of chats (`PushRegistration`, the account's own
server): `PeelPushRegisterWithHub` has no say in it.

## Not covered

- A member who removes the link on the server's side (Connect): Peel can no
  longer take the phone off. They turn the kinds off in the Alerts app.
- A tap opens Peel, not the alert.
