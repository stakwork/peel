#!/bin/sh
# Builds .build/PeelApprovals.app, a Peel for trying approvals by hand
# (docs/strut-run.md, "Trying it"). It runs beside the Peel in daily use and
# shares nothing with it: its own bundle ID (so its own preferences), no
# Keychain and no `peel:` handler, for a development profile only. Signed on
# this Mac alone, with no request to Apple. It does not open it.
# Usage: scripts/try-approvals.sh
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/.build/PeelApprovals.app"
IDENTITY="$("$ROOT/scripts/signing-identity.sh")"
sign() { codesign --force --sign "$IDENTITY" --options runtime --timestamp=none "$1"; }
cd "$ROOT"
LOG="$ROOT/.build/try-approvals.log"
xcodebuild -project Apps/Peel.xcodeproj -scheme "Peel macOS" -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/xcode -quiet CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO \
  PRODUCT_BUNDLE_IDENTIFIER=dev.peel.mac build > "$LOG" 2>&1 || { echo "the build failed; see $LOG" >&2; exit 1; }
rm -rf "$APP"
ditto .build/xcode/Build/Products/Debug/Peel.app "$APP"
# The agent's strut and bridge are not needed here.
rm -rf "$APP/Contents/Strut" "$APP/Contents/Bridge"
plutil -replace CFBundleIdentifier -string dev.peel.mac.approvals "$APP/Contents/Info.plist"
plutil -remove CFBundleURLTypes "$APP/Contents/Info.plist"
for framework in "$APP"/Contents/Frameworks/*.framework; do sign "$framework"; done
sign "$APP"
echo "$APP"
