#!/bin/sh
# Stages the tunnel to a person's own server (Tunnel/, docs/server-tunnel.md),
# for embed-strut.sh to copy into Contents/Tunnel: built for Apple silicon from
# this checkout's Tunnel/, with the dependencies its Cargo.lock pins.
# Usage: scripts/stage-tunnel.sh    (needs cargo, rustup.rs)
#        scripts/stage-tunnel.sh --source   prints which source this checkout has
# Out: ~/Library/Caches/dev.peel.build/tunnel (or $PEEL_TUNNEL_STAGE), shared by
# every checkout. Run it once, and after Tunnel/ changes.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$(cd "$ROOT/Tunnel" && cat Cargo.toml Cargo.lock src/*.rs | shasum -a 256 | awk '{ print $1 }')"
[ "${1:-}" != --source ] || { echo "$SOURCE"; exit 0; }
OUT="${PEEL_TUNNEL_STAGE:-$HOME/Library/Caches/dev.peel.build/tunnel}"
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
command -v cargo > /dev/null || { echo "stage-tunnel: needs cargo (rustup.rs)" >&2; exit 1; }
[ "$(uname -m)" = arm64 ] || { echo "stage-tunnel: Apple silicon only" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"
WORK="$(mktemp -d "$OUT.new.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' INT TERM HUP
BUILT="${CARGO_TARGET_DIR:-$ROOT/Tunnel/target}"
CARGO_TARGET_DIR="$BUILT" cargo build --quiet --release --locked --manifest-path "$ROOT/Tunnel/Cargo.toml"
cp "$BUILT/release/peel-tunnel" "$WORK/peel-tunnel"
echo "$SOURCE" > "$WORK/STAGED_FROM"
rm -rf "$OUT"
mv "$WORK" "$OUT"
du -sh "$OUT"
