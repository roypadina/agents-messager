#!/bin/bash
# A throwaway relay on this machine: `wrangler dev` of relay/ on a free port, everything it writes under STATE_DIR.
#
#   Scripts/local-relay.sh STATE_DIR
#
# Prints the relay URL (http://localhost:<port>) as its first line, then BECOMES wrangler (exec): the caller stops the relay
# by the pid it started, never by name. Prerequisites: wrangler, python3.
set -eu
[ $# = 1 ] || { echo "usage: $0 STATE_DIR" >&2; exit 2; }
for t in wrangler python3; do command -v "$t" >/dev/null || { echo "local-relay: missing prerequisite: $t" >&2; exit 2; }; done
REPO=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$1"; STATE=$(cd "$1" && pwd)
# a copy, so wrangler's scratch files never land in the source tree and two relays share nothing
mkdir -p "$STATE/worker"
cp -R "$REPO/relay/src" "$REPO/relay/wrangler.toml" "$STATE/worker/"
# two free ports, held open together so they differ: the relay and wrangler's inspector (its fixed default would clash)
read -r PORT INSPECT < <(python3 -I -c 'import socket
s = [socket.socket() for _ in range(2)]
for x in s: x.bind(("127.0.0.1", 0))
print(*[x.getsockname()[1] for x in s])')
echo "http://localhost:$PORT"
cd "$STATE/worker"
export CI=1 WRANGLER_SEND_METRICS=false WRANGLER_LOG_PATH="$STATE/wrangler-logs" WRANGLER_REGISTRY_PATH="$STATE/registry" MINIFLARE_REGISTRY_PATH="$STATE/registry"
exec wrangler dev --local --ip 127.0.0.1 --port "$PORT" --inspector-port "$INSPECT" --persist-to "$STATE/data"
