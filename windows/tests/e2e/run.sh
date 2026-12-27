#!/bin/bash
# Scripts/e2e-headless.sh with real Windows processes on a PC that is reached over ssh.
#
#   windows/tests/e2e/run.sh HOST FOLDER OUT PAIRING... [-- MAC-BINARY]
#
#   HOST        ssh name of the PC; key login, cmd as the shell, .NET 10 runtime and node >= 18 on it
#   FOLDER      a new folder on the PC, for example C:\Users\me\am-e2e-1200; it is made here and removed at the end
#   OUT         folder on this machine for the case table and the logs of each pairing
#   PAIRING     who runs home a (inviter), b (invitee) and c: w = the C# exe on the PC, m = MAC-BINARY here; www, wmw, mwm
#
# The relay is a local one on this machine. The PC reaches it under the same http://localhost:<port> through the ssh connection.
# One set of cases: win-shim.py takes the place of the binary. Everything started is stopped by its pid.
set -u
[ $# -ge 4 ] || { sed -n '2,/^[^#]/p' "$0" | sed '$d'; exit 2; }
die() { echo "e2e-windows: $*" >&2; exit 2; }
HOST=$1 DIR=$2 OUT=$3; shift 3
PAIRINGS="" MAC=""
while [ $# -gt 0 ]; do
  case $1 in --) MAC=${2:-}; break ;; [wm][wm][wm]) PAIRINGS="$PAIRINGS $1" ;; *) die "PAIRING is three letters, w or m: $1" ;; esac
  shift
done
case $DIR in *[!A-Za-z0-9:\\._-]*) die "FOLDER: letters, digits, \\ . _ - only" ;; [A-Za-z]:\\?*) ;; *) die "FOLDER must be a full Windows path" ;; esac
case $PAIRINGS in *m*) [ -x "$MAC" ] || die "no Mac binary: $MAC" ;; esac
HERE=$(cd "$(dirname "$0")" && pwd -P); REPO=$(cd "$HERE/../../.." && pwd)  # -P: below a link such as /tmp, dotnet leaves packages out
mkdir -p "$OUT" && OUT=$(cd "$OUT" && pwd) || exit 2
W=$(mktemp -d /tmp/amwin.XXXXXX) || exit 2
PIDS="" MADE=0
stop() {  # our own children, by pid
  local p
  for p in $PIDS; do [ "$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')" = $$ ] && kill "$p" && wait "$p" 2>/dev/null; done
  PIDS=""
}
finish() {
  trap - EXIT INT TERM
  stop
  if [ $MADE = 1 ]; then
    local left; left=$(echo '{"end":true}' | ssh "$HOST" "node $DIR\\remote.js")
    case $left in '{"left":""}') ssh "$HOST" "rmdir /s /q $DIR" ;; *) echo "e2e-windows: $DIR stays, processes still run: $left" >&2 ;; esac
  fi
  rm -rf "$W"
}
trap finish EXIT
trap 'exit 130' INT TERM

dotnet publish "$REPO/windows/src/Cli" -c Debug -r win-x64 --self-contained false -o "$W/up/bin" --nologo -v q || die "publish failed"
cp "$HERE/remote.js" "$W/up/"
ssh "$HOST" "mkdir $DIR" || die "cannot make $DIR (it must not exist)"
MADE=1
COPYFILE_DISABLE=1 tar -C "$W/up" -cf - . | ssh "$HOST" "tar -xf - -C $DIR" || die "copy failed"

BAD=0
for p in $PAIRINGS; do
  S="$W/$p"; ROOT=$(mktemp -u /tmp/ame2e.XXXXXX); mkdir "$S" "$S/pc"
  "$REPO/Scripts/local-relay.sh" "$S/relay" >"$S/relay.log" 2>&1 & PIDS="$PIDS $!"
  for _ in $(seq 60); do
    RELAY=$(grep -m1 '^http://localhost:' "$S/relay.log") && curl -fs -m 2 "$RELAY/v1/health" >/dev/null && break
    RELAY=""; sleep 1
  done
  [ -n "$RELAY" ] || die "the local relay did not come up"
  PORT=${RELAY##*:}
  ssh -M -N -S "$S/short" -o ExitOnForwardFailure=yes -R "$PORT:127.0.0.1:$PORT" "$HOST" & PIDS="$PIDS $!"
  ssh -M -N -S "$S/long" "$HOST" & PIDS="$PIDS $!"
  for _ in $(seq 20); do [ -S "$S/short" ] && [ -S "$S/long" ] && break; sleep 0.5; done
  ssh -S "$S/short" "$HOST" "curl -fs -m 5 $RELAY/v1/health" >/dev/null || die "the PC does not reach the relay"
  python3 -I -c 'import json,sys; print(json.dumps(dict(zip(["host","dir","homes","root","work"], sys.argv[1:]))))' "$HOST" "$DIR" "$p" "$ROOT" "$S" >"$S/config.json"
  printf '#!/bin/sh\nexec python3 -I "%s" "%s" "$@"\n' "$HERE/win-shim.py" "$S/config.json" >"$S/pc/windows-csharp"
  chmod +x "$S/pc/windows-csharp"
  bin() { [ "$1" = w ] && echo "$S/pc/windows-csharp" || echo "$MAC"; }
  "$REPO/Scripts/e2e-headless.sh" --relay "$RELAY" --root "$ROOT" --out "$OUT/$p" \
    --bin-a "$(bin "${p:0:1}")" --bin-b "$(bin "${p:1:1}")" --bin-c "$(bin "${p:2:1}")" >"$OUT/$p.txt" 2>&1 &
  E2E=$!; PIDS="$E2E $PIDS"
  wait $E2E || BAD=1
  echo "$p: $(tail -1 "$OUT/$p.txt")"
  stop
done
exit $BAD
