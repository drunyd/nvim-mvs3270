#!/usr/bin/env bash
# Offline test of the logoff path: escape from a panel, send the command, verify from the
# screen (not from a Hercules console we do not have), and shout when it cannot be confirmed.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

LOG=$(mktemp); export LOG
MVS_CACHE=$(mktemp -d); export MVS_CACHE
. "$HERE/lib/session.sh"
MVS_HOST=127.0.0.1 MVS_PORT=3270 MVS_USER=HERC01 MVS_PASS=x MVS_QUIET=1
MVS_READY_PATTERN='READY'
LOGGED_OFF_PAT='Velliv|WELCOME'
SCREEN="READY"; OUT=0; EVENTS=""

act() {
  printf '%s' "[$1]" >> "$LOG"
  case "$1" in
    Clear) [ "$OUT" = 1 ] || SCREEN="" ;;
    Enter) [ "$OUT" = 1 ] || case "$SCREEN" in ""|WELCOME*) SCREEN="READY" ;; esac ;;
    'PF(3)') [ "$OUT" = 1 ] || SCREEN="READY" ;;
    'String("LOGOFF")') if [ "$OUT" = 0 ] && [ "$SCREEN" = "READY" ]; then SCREEN="WELCOME"; OUT=1; fi ;;
  esac
  return 0
}
scrn() { printf '%s\n' "$SCREEN"; }
_wait_pat() { printf '%s\n' "$SCREEN" | grep -qiE "$1"; }
_wait_change() { return 0; }
_verify_logoff_log() { return 1; }
_http_available() { return 1; }
_ispf_shown() { return 1; }
_leave_ispf() { return 1; }
_clear_reenter() { return 1; }
mvs_ready() { act Clear; act Enter; }
_vlog() { :; }
_log() { :; }
_log_add() { :; }
mvs_diag() { :; }
_progress() { EVENTS="$EVENTS#$1 $2|"; }

reset_state() { SCREEN="READY"; OUT=0; EVENTS=""; : > "$LOG"; _mvs_started=1; _mvs_logged_on=1
                _mvs_attached=0; _mvs_creds_sent=1; }

echo "== from an unknown panel: escape, then logoff"
reset_state; SCREEN="SOME UTILITY PANEL ==>";
mvs_logoff
check "the logoff is confirmed"            'printf "%s" "$EVENTS" | grep -q "#logoff HERC01"'
check "no failure event"                   '! printf "%s" "$EVENTS" | grep -q "#fail"'
check "the command was sent once"          '[ "$(grep -o "String(\"LOGOFF\")" "$LOG" | wc -l)" = 1 ]'
check "the screen was cleared first"       'grep -q "\[Clear\]" "$LOG"'
check "we ended logged off"                '[ "$OUT" = 1 ]'

echo "== already at the prompt"
reset_state;
mvs_logoff
check "logoff confirmed"                   'printf "%s" "$EVENTS" | grep -q "#logoff HERC01"'
check "no unnecessary paging out"          '! grep -q "PF(3)" "$LOG"'

echo "== a host that ignores the first attempt still ends logged off"
reset_state; SCREEN="READY"
# the first LOGOFF is swallowed, the second works
_orig_act=$(declare -f act)
act() {
  printf '%s' "[$1]" >> "$LOG"
  case "$1" in
    'String("LOGOFF")')
      if [ "$(grep -o 'String("LOGOFF")' "$LOG" | wc -l)" -ge 2 ]; then SCREEN="WELCOME"; OUT=1; fi ;;
    Enter) [ "$OUT" = 1 ] || case "$SCREEN" in ""|WELCOME*) SCREEN="READY" ;; esac ;;
    Clear) [ "$OUT" = 1 ] || SCREEN="" ;;
    'PF(3)') SCREEN="READY" ;;
  esac
  return 0
}
mvs_logoff
check "it retried and confirmed"            'printf "%s" "$EVENTS" | grep -q "#logoff HERC01"'
check "the command went twice"              '[ "$(grep -o "String(\"LOGOFF\")" "$LOG" | wc -l)" = 2 ]'
eval "$_orig_act"

echo "== a host that never lets go is reported loudly"
reset_state; SCREEN="READY"
act() { printf '%s' "[$1]" >> "$LOG"; case "$1" in Clear) SCREEN="";; Enter) SCREEN="READY";; esac; return 0; }
mvs_logoff
check "a #fail event is emitted"            'printf "%s" "$EVENTS" | grep -q "#fail logoff HERC01 not confirmed"'
check "and it is not reported as logged off" '! printf "%s" "$EVENTS" | grep -q "#logoff"'

echo "== custom logoff command"
reset_state; SCREEN="READY"; MVS_LOGOFF_COMMAND='=X'
act() { printf '%s' "[$1]" >> "$LOG"; case "$1" in
  'String("=X")') SCREEN="WELCOME"; OUT=1 ;; esac; return 0; }
mvs_logoff
check "the configured command is used"      'grep -q "String(\"=X\")" "$LOG"'

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
