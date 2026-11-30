#!/bin/bash
# Attach-mode test: start an emulator, log on by hand, then let the plugin borrow it.
#   MVS_PASS=... ./test/attach.sh
set -uo pipefail
PORT=${ATTACH_PORT:-4501}
HOST=${MVS_HOST:-192.168.1.142}
USER=${MVS_USER:-HERC01}
: "${MVS_PASS:?set MVS_PASS}"

s3270 -scriptport "$PORT" -model 4 "$HOST" 3270 >/tmp/mvs-attach.log 2>&1 &
EMU=$!
export X3270PORT=$PORT
a() { x3270if "$1" >/dev/null 2>&1; }
waitfor() { # waitfor <ere> <tenths>
  local pat="$1" n="${2:-80}" i=0
  while [ "$i" -lt "$n" ]; do
    x3270if ascii 2>/dev/null | grep -qE "$pat" && return 0
    sleep 0.1; i=$((i + 1))
  done
  return 1
}
waitfor '.' 100 || { echo "emulator did not answer on port $PORT"; cat /tmp/mvs-attach.log; exit 1; }
a Clear
waitfor 'ENTER USERID|Logon' 80
a "String(\"$USER\")"; a Enter
waitfor 'PASSWORD' 80
a "String(\"$MVS_PASS\")"; a Enter
for _ in 1 2 3 4 5 6 7 8; do
  x3270if ascii | grep -q "TSO Applications" && break
  a Enter; sleep 0.4
done
a 'PF(3)'
waitfor 'READY' 80 || true
printf 'manual session     : %s\n' "$(x3270if ascii | grep -q READY && echo 'at READY' || echo 'NOT at READY')"

ATTACH_PORT=$PORT nvim --headless --clean \
  --cmd "set rtp+=$(cd "$(dirname "$0")/.." && pwd)" -l "$(dirname "$0")/attach.lua"

printf 'session after work : %s / %s\n' \
  "$(kill -0 $EMU 2>/dev/null && echo alive || echo gone)" \
  "$(x3270if ascii | grep -q READY && echo 'logged on' || echo 'not logged on')"
a 'String("LOGOFF")'; a Enter; sleep 2
unset X3270PORT
kill $EMU 2>/dev/null
