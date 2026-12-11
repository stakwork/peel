#!/bin/sh
# Runs nostr-relay on loopback (127.0.0.1:8096) in strut's network namespace.
# Caddy proxies /nostr/* over TLS on the peer port.
set -u

DATA_DIR="${NOSTR_DATA_DIR:-/data/nostr/store}"
RELAY_PORT="${NOSTR_RELAY_PORT:-8096}"

mkdir -p "$DATA_DIR"
chmod 700 "$DATA_DIR" 2>/dev/null || true

exec env \
    NOSTR_DATA_DIR="$DATA_DIR" \
    NOSTR_RELAY_HOST="127.0.0.1" \
    NOSTR_RELAY_PORT="$RELAY_PORT" \
    node /app/relay.mjs
