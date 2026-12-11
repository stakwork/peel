#!/bin/sh
# gate.sh NAME COMMAND…: runs COMMAND (strut or the bridge) only while this
# box holds Peel Home (README.md, "How it fits together"). Its values are in
# /data/env/NAME/: what the move carried and this box's own host.env. Only
# the keys NAME takes are read, and never run: a move can't set PATH,
# NODE_OPTIONS or LD_PRELOAD. The bridge starts only once strut answers
# /health, and starts again whenever strut does.
#
# It also keeps the programs that share strut's network in it: when strut's
# mark changes, the gate exits, and Docker starts the container again in
# strut's network. The peer port's Caddy (NAME peer) only does that: it
# takes no values and runs with or without Peel Home, since its CA must exist
# before the move that hands it to the Mac.
set -u

# Reads FILE's KEY='value' lines (strut move's format: ' escaped as '\'')
# without running them: a moved file is untrusted. Every line must have that
# shape, or the whole file is refused. Calls `each KEY VALUE` for each line.
read_env() {
    n=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [ -z "$line" ] && continue
        key=${line%%=*} quoted=${line#*=}
        case $key in '' | [!A-Za-z_]* | *[!A-Za-z0-9_]*) echo "gate: $1: line $n is not KEY='value'; refused" >&2; return 1 ;; esac
        case $quoted in \'*\') ;; *) echo "gate: $1: line $n ($key) is not KEY='value'; refused" >&2; return 1 ;; esac
        inner=${quoted#\'} inner=${inner%\'}
        case $(printf '%s' "$inner" | sed "s/'\\\\''//g") in *\'*) echo "gate: $1: line $n ($key) is not KEY='value'; refused" >&2; return 1 ;; esac
        each "$key" "$(printf '%s' "$inner" | sed "s/'\\\\''/'/g")"
    done <"$1"
}

# gate.sh get FILE KEY: KEY's value, for setup.sh.
if [ "${1:-}" = get ]; then
    want=$3 found=
    each() { [ "$1" = "$want" ] && found=$2; return 0; }
    read_env "$2" || exit 1
    printf '%s' "$found"
    exit 0
fi

# gate.sh check NAME: exits 0 iff NAME is ready to start (for tests and scripts).
check_only=0
if [ "${1:-}" = check ]; then
    check_only=1
    shift
fi

name=$1
shift
data_dir=${PEEL_DATA_DIR:-/data}
env=$data_dir/env/$name
gate=$data_dir/gate
# strut's gate writes two marks, each a new value:
# - strut.ready each time strut answers /health after a start. The bridge
#   starts on one and follows it: its first turn needs strut.
# - strut.box each time strut's container starts, with a new network. The
#   peer follows that: strut starting again inside its container keeps it.
ready=$gate/strut.ready
# gated: runs only with Peel Home, with its values and a heartbeat for setup.sh.
# optional: runs only when its protocol is enabled (gate/$name.enabled or *_ENABLED=1).
# follow: the mark whose change restarts this container.
case $name in
strut) gated=1 optional= follow= moved=$env/home.env keys="STRUT_SECRET_KEY|STRUT_API_KEY" ;;
bridge) gated=1 optional= follow=$ready moved=$env/bridge.env keys="BROKER_URL|BRIDGE_DEVICE|RUNNER_ALIAS|BRIDGE_WORKFLOW|BRIDGE_ACTOR|RUNNER_ADMIN_TOKEN|BRIDGE_TOKEN|BRIDGE_STRUT_KEY" ;;
signal) gated=1 optional=1 follow=$gate/strut.box moved=$env/signal.env keys="STRUT_API_KEY|SIGNAL_STORAGE_KEY|SIGNAL_PUSH_URL|SIGNAL_PUSH_TOKEN" ;;
nostr) gated=1 optional=1 follow=$gate/strut.box moved=$env/nostr.env keys="STRUT_API_KEY|NOSTR_STORAGE_KEY|NOSTR_PUSH_URL|NOSTR_PUSH_TOKEN" ;;
peer) gated= optional= follow=$gate/strut.box ;;
*) echo "gate: unknown program $name" >&2; exit 2 ;;
esac

mark() { od -An -N8 -tx1 /dev/urandom | tr -d ' \n' >"$1.tmp" && mv "$1.tmp" "$1"; }
[ "$name" = strut ] && { rm -f "$ready"; mark "$gate/strut.box"; }

child= health=
nap() { sleep "$1" & wait $!; }
beat() { [ -z "$gated" ] || touch "$gate/$name.running"; }
# Stops the program and everything it started (gate.sh is the container's
# first process), keeping the heartbeat fresh while it waits, then removes
# the heartbeat: setup.sh reads a missing or stale one as "stopped".
stop_child() {
    if [ -n "$child" ]; then
        kill -TERM "$child" 2>/dev/null
        t=0
        while kill -0 "$child" 2>/dev/null && [ "$t" -lt 50 ]; do beat; nap 1; t=$((t + 1)); done
        kill -KILL "$child" 2>/dev/null
        wait "$child" 2>/dev/null
        child=
    fi
    [ -n "$health" ] && kill "$health" 2>/dev/null
    health=
    kill -TERM -1 2>/dev/null; nap 1; kill -KILL -1 2>/dev/null
    rm -f "$gate/$name.running"
    [ "$name" = strut ] && rm -f "$ready"
    return 0
}
trap 'stop_child; exit 0' TERM INT

protocol_enabled() {
    [ -z "$optional" ] && return 0
    [ -f "$gate/$name.enabled" ] && return 0
    case $name in
    signal) [ "${SIGNAL_ENABLED:-}" = "1" ] && return 0 ;;
    nostr) [ "${NOSTR_ENABLED:-}" = "1" ] && return 0 ;;
    esac
    return 1
}

has_home() {
    [ -z "$gated" ] && return 0
    protocol_enabled && [ -f "$moved" ] && [ -f "$env/host.env" ] && [ ! -f "$gate/stop" ]
}
missing() {
    [ -f "$gate/stop" ] && { echo "a send-back (see the setup service)"; return; }
    protocol_enabled || { echo "protocol $name is disabled (enable with: setup.sh enable $name)"; return; }
    [ -f "$moved" ] || { echo "$moved"; return; }
    echo "$env/host.env"
}

if [ "$check_only" = 1 ]; then
    if has_home; then
        exit 0
    else
        echo "gate: $name waits for Peel Home ($(missing))" >&2
        exit 1
    fi
fi

# Exports the keys this program takes; this box's host.env, read last, wins.
export_keys() {
    [ -z "$gated" ] && return 0
    each() { case "|$keys|" in *"|$1|"*) export "$1=$2" ;; esac; }
    read_env "$moved" && read_env "$env/host.env"
}

# The mark as it was when this container started (taken once it exists): a
# change, even while the program is down, means another network.
started=
while :; do
    if ! has_home; then
        stop_child
        echo "gate: $name waits for Peel Home ($(missing))"
        while ! has_home; do nap 2; done
    fi
    if [ "$name" = bridge ]; then
        [ -s "$ready" ] || echo "gate: bridge waits for strut"
        while has_home && [ ! -s "$ready" ]; do nap 2; done
    fi
    [ -n "$started" ] || started=$(cat "$follow" 2>/dev/null)
    # The heartbeat before the program, then the stop check again: setup.sh
    # writes the stop request before it looks at the heartbeat.
    beat
    has_home || continue
    (export_keys || exit 1; exec "$@") &
    child=$!
    if [ "$name" = strut ]; then
        rm -f "$ready"
        (until curl -fsS -o /dev/null "http://127.0.0.1:${STRUT_PORT:-3000}/health" 2>/dev/null; do sleep 1; done
            mark "$ready") &
        health=$!
    fi
    # The heartbeat every 10 s (setup.sh allows 30), the checks every 2.
    i=0
    while kill -0 "$child" 2>/dev/null && has_home; do
        [ $((i % 5)) -eq 0 ] && beat
        i=$((i + 1))
        if [ -n "$follow" ] && [ -s "$follow" ] && [ "$(cat "$follow")" != "$started" ]; then
            echo "gate: strut started again; restarting $name's container to rejoin its network"
            stop_child
            exit 1
        fi
        nap 2
    done
    if kill -0 "$child" 2>/dev/null; then
        echo "gate: stopping $name"
        stop_child
    else
        wait "$child"
        echo "gate: $name ended ($?); starting it again in 5 seconds"
        child=
        stop_child
        nap 5
    fi
done
