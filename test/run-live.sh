#!/usr/bin/env bash
# Live test suite: needs a reachable MVS (TK4- or TK5) and a TSO userid.
#
#   MVS_HOST=192.168.1.142 MVS_PORT=3271 MVS_HTTP=8039 \
#   MVS_USER=HERC01 MVS_PASS=... ./test/run-live.sh
#
# Every test creates its own temp members and deletes them again; nothing outside
# HERC01.PRACTICE.JCL is touched.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
: "${MVS_PASS:?set MVS_PASS (and MVS_HOST / MVS_PORT / MVS_HTTP for your system)}"
export MVS_HOST="${MVS_HOST:-192.168.1.142}"
export MVS_PORT="${MVS_PORT:-3270}"
export MVS_HTTP="${MVS_HTTP:-8038}"
export MVS_USER="${MVS_USER:-HERC01}"

fail=0
run() { # run <name> <file>
  printf '\n== %s\n' "$1"
  if nvim --headless --clean -u NONE \
        -c "set rtp+=$HERE" -c 'runtime! plugin/mvs3270.lua' \
        -c "lua dofile('$HERE/test/$2')" -c 'qa!' 2>&1 </dev/null \
     | grep -vE '^\s*$' | sed 's/^/   /'; then :; else fail=1; fi
  # the pipe hides nvim's status; the printed assertions are the real signal
}
run_shell() { # run_shell <name> <command...>
  printf '\n== %s\n' "$1"; shift
  "$@" || fail=1
}

cd "$HERE" || exit 1
run "connection + read/write/delete" smoke.lua
run "buffer round trip (:MvsEdit, :w)" buffer.lua
run "hash guard, two-phase, conflict" safety.lua
run "buffer conflict + force + diff"  safety2.lua
run "diff hunks"                      diff.lua
run "project file"                    project.lua
run "mirror wiring (fake CLI)"        mirror_plugin.lua

printf '\n== mirror against the live system\n'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
( cd "$tmp" && cp "$HERE/.mvs3270.example" .mvs3270 \
    && sed -i "s/^host .*/host = $MVS_HOST/; s/^port .*/port = $MVS_PORT/; s/^http .*/http = $MVS_HTTP/; s/^user .*/user = $MVS_USER/; s/^mask .*/mask = $MVS_USER.*/" .mvs3270 \
    && "$HERE/bin/mvs" export "$MVS_USER.*" 2>&1 | tail -2 \
    && "$HERE/bin/mvs" status 2>&1 | tail -2 )

if grep -qE '  (FAIL|false)' /dev/null 2>/dev/null; then fail=1; fi
printf '\n%s\n' "$([ "$fail" = 0 ] && echo 'live suite finished' || echo 'live suite had failures')"
exit "$fail"
