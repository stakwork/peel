#!/bin/sh
# Runs signal-cli in JSON-RPC TCP daemon mode alongside signal-relay on loopback.
# Both live in strut's network namespace (127.0.0.1); Caddy proxies /signal/*
# over TLS on the peer port.
set -u

DATA_DIR="${SIGNAL_DATA_DIR:-/data/signal/store}"
CLI_DIR="$DATA_DIR/signal-cli"
CLI_PORT="${SIGNAL_CLI_PORT:-7583}"
RELAY_PORT="${SIGNAL_RELAY_PORT:-8095}"

mkdir -p "$DATA_DIR" "$CLI_DIR"
chmod 700 "$DATA_DIR" "$CLI_DIR" 2>/dev/null || true

cli_pid=
relay_pid=

cleanup() {
    [ -n "$relay_pid" ] && kill -TERM "$relay_pid" 2>/dev/null || true
    [ -n "$cli_pid" ] && kill -TERM "$cli_pid" 2>/dev/null || true
    wait 2>/dev/null || true
    exit 0
}
trap cleanup TERM INT

signal-cli --config "$CLI_DIR" daemon --tcp "127.0.0.1:${CLI_PORT}" &
cli_pid=$!

SIGNAL_DATA_DIR="$DATA_DIR" \
SIGNAL_CLI_HOST="127.0.0.1" \
SIGNAL_CLI_PORT="$CLI_PORT" \
SIGNAL_CLI_ATTACHMENTS_DIR="$CLI_DIR/attachments" \
SIGNAL_RELAY_HOST="127.0.0.1" \
SIGNAL_RELAY_PORT="$RELAY_PORT" \
node /app/relay.mjs &
relay_pid=$!

# Exit if either process dies so gate.sh / Docker restarts cleanly.
while kill -0 "$cli_pid" 2>/dev/null && kill -0 "$relay_pid" 2>/dev/null; do
    sleep 2
done

cleanup
