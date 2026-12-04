#!/usr/bin/env bash
# Offline test for the login script engine (lib/session.sh): ordering, ${...} substitution,
# field: positioning, failure reporting and the profile presets. The screen is simulated.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

MVS_CACHE="$WORK/cache"; mkdir -p "$MVS_CACHE"
MVS_HOST=127.0.0.1; MVS_PORT=3270; MVS_USER=HERC01; MVS_PASS=CUL8TR; MVS_APPLID=TSOX
MVS_READY_PATTERN=READY; MVS_LOGIN_TIMEOUT=1000; MVS_QUIET=1
. "$HERE/lib/session.sh"

# ---- simulated terminal -------------------------------------------------------
SCREEN="VTAM LOGON ===>"
ACTIONS="$WORK/actions"
: > "$ACTIONS"
act() {
  printf '%s\n' "$1" >> "$ACTIONS"
  case "$1" in
    'String("LOGON APPLID(TSOX)")') SCREEN="IKJ56700A ENTER USERID -" ;;
    'String("HERC01")')             SCREEN="ENTER CURRENT PASSWORD FOR HERC01" ;;
    'String("CUL8TR")')             SCREEN="WELCOME TO TSO ***" ;;
    Clear)                          SCREEN="" ;;
    Enter)                          case "$SCREEN" in
                                      *WELCOME*) SCREEN="READY" ;;
                                    esac ;;
  esac
  return 0
}
scrn() { printf '%s\n' "$SCREEN"; }
_wait_pat() { # <regex> [ms]
  local i
  for i in 1 2 3; do
    printf '%s\n' "$SCREEN" | grep -qiE "$1" && return 0
    return 1
  done
  return 1
}
mvs_diag() { :; }
_log() { :; }
_vlog() { :; }
mvs_login() { return 0; }
mvs_ready() { act Clear; act Enter; return 0; }
_reach_ready() { return 1; }   # the walk is exercised elsewhere; here the script must finish

echo "== a script for a VTAM screen -> LOGON APPLID -> TSO"
cat > "$WORK/vtam.login" <<'LOGIN'
# VTAM general logon screen
wait:VTAM|Logon ===>
type:LOGON APPLID(${APPLID})
enter
wait:IKJ56700A|ENTER USERID
type:${USER}
enter
wait:PASSWORD
type:${PASS}
enter
wait:READY|WELCOME
LOGIN
MVS_LOGIN_SCRIPT="$WORK/vtam.login"
_login_script_run; rc=$?
check "script runs to the end"          '[ "$rc" = 0 ]'
check "the VTAM command used the applid" 'grep -qxF "String(\"LOGON APPLID(TSOX)\")" "$ACTIONS"'
check "the userid was substituted"       'grep -qxF "String(\"HERC01\")" "$ACTIONS"'
check "the password was substituted"     'grep -qxF "String(\"CUL8TR\")" "$ACTIONS"'
check "the password marks credentials"   '[ "$_mvs_creds_sent" = 1 ]'
check "the order is command -> user -> pass" '[ "$(grep -c String "$ACTIONS")" = 3 ] && [ "$(grep -n "APPLID" "$ACTIONS" | cut -d: -f1)" -lt "$(grep -n "HERC01" "$ACTIONS" | cut -d: -f1)" ]'

echo "== a multi-field panel: type, tab, type"
: > "$ACTIONS"
SCREEN="TSO/E LOGON ===>"
cat > "$WORK/fields.login" <<'LOGIN'
wait:TSO/E LOGON
type:${USER}
tab
type:${PASS}
enter
wait:READY
LOGIN
MVS_LOGIN_SCRIPT="$WORK/fields.login"; _mvs_creds_sent=0
_login_script_run; rc=$?
check "tab between the fields"          '[ "$(sed -n "1p;2p;3p" "$ACTIONS" | tr "\n" " ")" = "String(\"HERC01\") Tab String(\"CUL8TR\") " ]'

echo "== field: absolute positioning"
: > "$ACTIONS"
SCREEN="TSO/E APPLICATION MENU"
cat > "$WORK/pos.login" <<'LOGIN'
wait:TSO/E
field:4,16:${USER}
field:5,16:${PASS}
enter
wait:READY
LOGIN
MVS_LOGIN_SCRIPT="$WORK/pos.login"; _mvs_creds_sent=0
_login_script_run; rc=$?
check "MoveCursor before typing"        'grep -qxF "MoveCursor(4,16)" "$ACTIONS" && grep -qxF "MoveCursor(5,16)" "$ACTIONS"'

echo "== a step that never matches fails with its number"
SCREEN="SOMETHING ELSE"
cat > "$WORK/bad.login" <<'LOGIN'
wait:VTAM LOGON
type:hello
LOGIN
MVS_LOGIN_SCRIPT="$WORK/bad.login"
if _login_script_run; then rc=0; else rc=1; fi
check "the step fails"                  '[ "$rc" = 1 ]'
check "the error names step 1"          'printf "%s" "$MVS_LAST_ERROR" | grep -q "step 1"'

echo "== unknown action is refused"
SCREEN="VTAM LOGON"
printf 'wait:VTAM LOGON\nfrobnicate:now\n' > "$WORK/odd.login"
MVS_LOGIN_SCRIPT="$WORK/odd.login"
if _login_script_run; then rc=0; else rc=1; fi
check "unknown action fails at step 2"  '[ "$rc" = 1 ] && printf "%s" "$MVS_LAST_ERROR" | grep -q "step 2"'

echo "== profiles"
check "profile tk4 exists"              '_login_profile_lines tk4 | grep -q "ENTER USERID"'
check "profile tk5 exists"              '_login_profile_lines tk5 | grep -q "PASSWORD"'
check "profile vtam_applid has the command" '_login_profile_lines vtam_applid | grep -q "LOGON APPLID"'
check "unknown profile is reported"     '_login_profile_lines nope >/dev/null 2>&1 || true; _login_profile_lines nope >/dev/null 2>&1; [ $? = 1 ]'

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
