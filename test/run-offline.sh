#!/usr/bin/env bash
# Everything that can be checked without a host: the bash mirror logic (fake MVS host)
# and the plugin wiring/picker (fake CLI, headless Neovim). No credentials needed.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
fail=0

echo "== bash mirror vs fake host"
bash "$HERE/test/mirror.sh" || fail=1

echo
echo "== plugin wiring (fake CLI)"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/mirror_plugin.lua')" -c 'qa!' || fail=1

echo
echo "== filetype of mirrored files"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/filetype.lua')" -c 'qa!' || fail=1

echo
echo "== picker"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/picker.lua')" -c 'qa!' || fail=1

echo
[ "$fail" = 0 ] && echo "offline tests: all green" || echo "offline tests: FAILURES"
exit "$fail"
