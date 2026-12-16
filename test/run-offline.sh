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
echo "== emulator invocation (port, TLS name)"
bash "$HERE/test/emulator_args.sh" || fail=1

echo
echo "== backup (fake host: JCL, guards, manifest, host scan)"
bash "$HERE/test/backup.sh" || fail=1

echo
echo "== logoff path (simulated screen)"
bash "$HERE/test/logoff.sh" || fail=1

echo
echo "== login script engine (simulated screen)"
bash "$HERE/test/login_script.sh" || fail=1

echo
echo "== import engine (fake host)"
bash "$HERE/test/import.sh" || fail=1

echo
echo "== PowerShell mirror (fake host)"
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File "$HERE/test/mirror-ps.ps1" || fail=1
elif [ -x /tmp/pwsh/pwsh ]; then
  /tmp/pwsh/pwsh -NoProfile -File "$HERE/test/mirror-ps.ps1" || fail=1
else
  echo "  (skipped: pwsh not found)"
fi

echo
echo "== :MvsTasks log (fake CLI)"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/tasks.lua')" -c 'qa!' || fail=1

echo
echo "== empty project (no .mvs3270): the panels open without a password"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/empty_project.lua')" -c 'qa!' || fail=1

echo
echo "== :MvsStage panel (fake CLI)"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/stage_panel.lua')" -c 'qa!' || fail=1

echo
echo "== PowerShell upload wait (a held file is a note, not a failure)"
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File "$HERE/test/tput-ps.ps1" || fail=1
elif [ -x /tmp/pwsh/pwsh ]; then
  /tmp/pwsh/pwsh -NoProfile -File "$HERE/test/tput-ps.ps1" || fail=1
else
  echo "  (skipped: pwsh not found)"
fi

echo
echo "== PowerShell backup (fake host)"
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File "$HERE/test/backup-ps.ps1" || fail=1
elif [ -x /tmp/pwsh/pwsh ]; then
  /tmp/pwsh/pwsh -NoProfile -File "$HERE/test/backup-ps.ps1" || fail=1
else
  echo "  (skipped: pwsh not found)"
fi

echo
echo "== PowerShell login script (simulated screen)"
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File "$HERE/test/login_script_ps.ps1" || fail=1
elif [ -x /tmp/pwsh/pwsh ]; then
  /tmp/pwsh/pwsh -NoProfile -File "$HERE/test/login_script_ps.ps1" || fail=1
else
  echo "  (skipped: pwsh not found)"
fi

echo
echo "== PowerShell import (fake host)"
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File "$HERE/test/import-ps.ps1" || fail=1
elif [ -x /tmp/pwsh/pwsh ]; then
  /tmp/pwsh/pwsh -NoProfile -File "$HERE/test/import-ps.ps1" || fail=1
else
  echo "  (skipped: pwsh not found)"
fi

echo
echo "== filetype of mirrored files"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/filetype.lua')" -c 'qa!' || fail=1

echo
echo "== :MvsPush (save + push)"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/push.lua')" -c 'qa!' || fail=1

echo
echo "== mask picker reads the CLI's list (bare array)"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/pick_from_host.lua')" -c 'qa!' || fail=1

echo
echo "== picker (two levels: datasets, then members)"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/picker_two_level.lua')" -c 'qa!' || fail=1

echo
echo "== picker"
nvim --headless --clean -u NONE -c "set rtp+=$HERE" \
     -c "lua dofile('$HERE/test/picker.lua')" -c 'qa!' || fail=1

echo
[ "$fail" = 0 ] && echo "offline tests: all green" || echo "offline tests: FAILURES"
exit "$fail"
