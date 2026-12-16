#!/bin/bash
# Attach-mode test: leave a logged-on emulator session behind, then let the plugin borrow it.
#
#   MVS_PASS=... [MVS_HOST=...] [MVS_PORT=3270] ./test/attach.sh
#
# The logon is done by the CLI itself (so this test cannot rot when the host's panels change):
# it runs `mvs health`, and as soon as it has logged on the CLI process is killed *hard* -
# s3270 is its child and stays behind, logged on, parked at READY. Then the plugin attaches to
# that script port, works, and must leave it logged on.
set -uo pipefail
PORT=${ATTACH_PORT:-4501}
HOST=${MVS_HOST:-192.168.1.142}
TN_PORT=${MVS_PORT:-3270}
USER=${MVS_USER:-HERC01}
: "${MVS_PASS:?set MVS_PASS}"

HERE=$(cd "$(dirname "$0")/.." && pwd)
BIN="$HERE/bin/mvs"
log=/tmp/mvs-attach-prep.log
export X3270PORT=$PORT

waitfor() { local pat="$1" n="${2:-100}" i=0; while [ "$i" -lt "$n" ]; do
    x3270if ascii 2>/dev/null | grep -qiE "$pat" && return 0; sleep 0.1; i=$((i + 1)); done; return 1; }

# --------------------------------------------------------------- a session to borrow
# An export keeps the CLI busy for a while after the logon, so killing it then is not a race
# against the logoff.
TMPMIRROR=$(mktemp -d)
MVS_SP="$PORT" MVS_HOST="$HOST" MVS_PORT="$TN_PORT" MVS_USER="$USER" MVS_PASS="$MVS_PASS" \
  MVS_PROGRESS=1 "$BIN" export "$USER.*" --to "$TMPMIRROR" --force > "$log" 2>&1 &
CLI=$!
i=0
while [ "$i" -lt 300 ]; do
  grep -q '#logon' "$log" 2>/dev/null && break
  kill -0 "$CLI" 2>/dev/null || break
  sleep 0.1; i=$((i + 1))
done
sleep 0.5
EMU=$(pgrep -f "^s3270 -scriptport $PORT" | head -1)
if [ -z "$EMU" ] || ! grep -q '#logon' "$log"; then
  echo "could not prepare a logged-on session on script port $PORT:"
  tail -4 "$log"
  [ -n "${EMU:-}" ] && kill "$EMU" 2>/dev/null
  rm -rf "$TMPMIRROR"
  exit 1
fi
# kill the CLI (s3270's parent), not the emulator: the session stays up, logged on. Whatever
# the screen shows after the abrupt kill, Clear+Enter puts TSO back at READY.
PARENT=$(ps -o ppid= -p "$EMU" 2>/dev/null | tr -d ' ')
[ -n "$PARENT" ] && kill -9 "$PARENT" 2>/dev/null
kill -9 "$CLI" 2>/dev/null
rm -rf "$TMPMIRROR"
i=0
until waitfor 'READY' 20; do
  x3270if 'Clear()' >/dev/null 2>&1; x3270if 'Enter()' >/dev/null 2>&1
  i=$((i + 1)); [ "$i" -ge 6 ] && break
done
waitfor 'READY' 20 || { echo "the borrowed session is not at READY"; x3270if ascii | tail -3; kill "$EMU" 2>/dev/null; exit 1; }
printf 'borrowed session   : alive on port %s, at READY\n' "$PORT"

# --------------------------------------------------------------- let the plugin borrow it
ATTACH_PORT=$PORT nvim --headless --clean \
  --cmd "set rtp+=$HERE" -l "$HERE/test/attach.lua"

printf 'session after work : %s / %s\n' \
  "$(kill -0 "$EMU" 2>/dev/null && echo alive || echo gone)" \
  "$(x3270if ascii 2>/dev/null | grep -q READY && echo 'still logged on' || echo 'NOT at READY')"

x3270if 'String("LOGOFF")' >/dev/null 2>&1; x3270if 'Enter()' >/dev/null 2>&1
waitfor 'Logon ===>|ENTER USERID' 60 || true      # leave the host tidy, do not strand the userid
x3270if 'Quit()' >/dev/null 2>&1
unset X3270PORT
kill "$EMU" 2>/dev/null
