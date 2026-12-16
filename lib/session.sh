#!/usr/bin/env bash
# mvs3270 session primitives - the sequences proven in m0/spike.sh.
# Sourced by bin/mvs. All host I/O is serialised: one action at a time.
#
# Design rules (each one was learned the hard way, see ../m0/NOTES.md):
#   1. The session is ALWAYS logged off, on every exit path, or the userid is stranded
#      in IKT108I "WAITING FOR RECONNECT" and only an IPL clears it.
#   2. READY is forced with Clear + Enter. Clear alone leaves an unformatted screen
#      (Transfer then fails with "input field too small") and Home() lands in a short
#      field. Never Home() before a Transfer.
#   3. Transfer() option names are case-sensitive and any option=value containing
#      parentheses must be quoted as a whole: "HostFile='DS(MEM)'".
#      The host dataset also needs TSO quoting inside.
#   4. Paged listings end with a "***" marker and no READY; each Enter() pages.
#   5. Before LOGOFF send Attn (PA1) to abort a pending IND$FILE.
#
# Performance: there are NO fixed sleeps on the fast path. Every wait is either the
# emulator's own Wait(n,Unlock) or a 50 ms screen poll, which took one full operation
# from ~23 s to ~2 s (see ../m0/NOTES.md cost breakdown).

MVS_HOST=${MVS_HOST:-192.168.1.142}
# TLS (TN3270E on 992, or any port where the certificate name differs from the address):
#   host = 10.1.2.3            tls_name = host.example.com
#   host = 10.1.2.3=host.example.com      (the x3270 "host=name" form) is accepted too
MVS_TLS_NAME=${MVS_TLS_NAME:-}
case "$MVS_HOST" in
  *=*)
    MVS_TLS_NAME="${MVS_TLS_NAME:-${MVS_HOST#*=}}"
    MVS_HOST="${MVS_HOST%%=*}"
    ;;
esac
MVS_PORT=${MVS_PORT:-3270}
MVS_HTTP=${MVS_HTTP:-8038}
MVS_USER=${MVS_USER:-HERC01}
MVS_PASS=${MVS_PASS:-}
MVS_SP=${MVS_SP:-0}          # 0 = pick a free port
MVS_MODEL=${MVS_MODEL:-4}
# Attach mode: drive an existing emulator's script port instead of logging on
# ourselves. Needed when the MVS userid may only have one TSO session at a time
# (TK4- / MVS allow one session per userid): the plugin borrows your c3270 session.
MVS_ATTACH=${MVS_ATTACH:-}
# The Hercules HTTP console (8038) is optional: it is only used to *verify* a logoff,
# to add hints to logon failures, and by the explicit `console` command. With only a
# 3270 connection available, set MVS_HTTP_CHECK=off (or leave auto and let the probe
# fail once) and everything else keeps working.
MVS_HTTP_CHECK=${MVS_HTTP_CHECK:-auto}      # auto | on | off
# Logon route: the panels between "password accepted" and a TSO command prompt are not
# the same everywhere (welcome text, broadcast messages, ISPF, a menu). The adaptive
# walk below handles the common cases; this lets you spell out the sequence for your
# system, e.g.  MVS_LOGON_ROUTE="enter,enter,pf3"
# Tokens: enter | pf1..pf24 | pa1 | pa2 | clear | attn | wait[:ms] | type:TEXT
MVS_LOGON_ROUTE=${MVS_LOGON_ROUTE:-}
# A login script replaces the built-in logon flow: one action per line, run right after the
# terminal connects (docs/LOGIN.md). MVS_LOGIN_PROFILE picks a built-in one when there is no
# script: tk4 | tk5 | vtam_applid.
MVS_LOGIN_SCRIPT=${MVS_LOGIN_SCRIPT:-}
MVS_LOGIN_PROFILE=${MVS_LOGIN_PROFILE:-}
MVS_APPLID=${MVS_APPLID:-TSO}
MVS_LOGIN_TIMEOUT=${MVS_LOGIN_TIMEOUT:-10000}   # ms a wait: step may take
# What counts as a command prompt (extended regex, case-insensitive).
MVS_READY_PATTERN=${MVS_READY_PATTERN:-READY}
# How many Enter presses without a screen change before giving up.
MVS_LOGON_ENTER_LIMIT=${MVS_LOGON_ENTER_LIMIT:-3}
_mvs_http_state=""                          # cached probe result

_mvs_creds_sent=0
_mvs_pid=""
_mvs_port=""
_mvs_started=0
_mvs_logged_on=0
_mvs_attached=0

# ---------------------------------------------------------------- diagnostics
# Every failed run leaves a self-contained report here: the command, the error text,
# the final screen (so you can see where an upload/download stopped) and the last
# console messages from the host.
MVS_CACHE=${MVS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/mvs3270}
MVS_LOG=$MVS_CACHE/last.log
MVS_LOG_PREV=$MVS_CACHE/last.log.prev
mkdir -p "$MVS_CACHE" 2>/dev/null

_log_file_init() { # _log_file_init <argv...>
  mkdir -p "$MVS_CACHE" 2>/dev/null
  # rotate: "mvs log" must show the *previous* run, not its own header
  [ -s "$MVS_LOG" ] && cp -f "$MVS_LOG" "$MVS_LOG_PREV" 2>/dev/null
  {
    echo "=== mvs3270 $(date -u +%Y-%m-%dT%H:%M:%SZ) ==="
    echo "host   : $MVS_HOST:$MVS_PORT (http $MVS_HTTP)"
    echo "user   : $MVS_USER"
    echo "command: $*"
    echo
  } > "$MVS_LOG" 2>/dev/null
}

_log_add() { [ -f "$MVS_LOG" ] && printf '%s\n' "$*" >> "$MVS_LOG" 2>/dev/null; return 0; }

_log_screen() { # snapshot the terminal - shows exactly where a transfer died
  [ "$_mvs_started" = 1 ] || return 0
  local s; s=$(scrn 2>/dev/null)
  [ -n "$s" ] || return 0
  {
    echo "--- screen ---"
    printf '%s\n' "$s" | grep -vE '^ *$'
  } >> "$MVS_LOG" 2>/dev/null
}

_log_host_messages() { # last console messages, for "why did it fail on the host"
  _http_available || return 0
  {
    echo "--- host console (last 25) ---"
    curl -s --max-time 6 "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog?ts=$$" 2>/dev/null \
      | tr -d '\000' | sed -e 's/<[^>]*>//g' \
      | grep -aE '(HH[CF]|IEE|IEA|IEF|IEC|IST|IKJ|IKT|IRA|IAT|\$HASP)' \
      | grep -av '^HHC00008I' | tail -25
  } >> "$MVS_LOG" 2>/dev/null
}

mvs_diag() { # mvs_diag <message> - record an error and context
  _log_add "ERROR: $*"
  [ -n "${MVS_LAST_ERROR:-}" ] && _log_add "emulator: $MVS_LAST_ERROR"
  _log_screen
  _log_host_messages
}

_log()  { [ "${MVS_QUIET:-0}" = 1 ] || printf '%s\n' "$*" >&2; }

# Progress events for a client that shows a task log: lines starting with '#' on stderr.
# Everything else on stderr stays a warning/error, so a terminal user still sees only noise.
MVS_PROGRESS=${MVS_PROGRESS:-0}
MVS_CANCEL_FILE=${MVS_CANCEL_FILE:-}

_progress() { # _progress <event> <text...>; the client shows these one line each
  [ "$MVS_PROGRESS" = 1 ] || return 0
  local ev="$1"; shift
  local text
  text=$(printf '%s' "$*" | tr '\r\n' '  ' | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/^ //' -e 's/ $//' -e 's/^\t*//')
  text=${text:0:200}
  printf '#%s %s\n' "$ev" "$text" >&2
  _log_add "#$ev $*"
  return 0
}

# Cancel: a client drops a file and the CLI stops at the next safe point - between two
# transfers, never mid-one - so the session is still logged off and nothing is half-written.
_cancel_set=0
_cancel_requested() {
  [ -n "$MVS_CANCEL_FILE" ] && [ -e "$MVS_CANCEL_FILE" ]
}

_cancel_check() { # returns 130 when the client asked to stop
  if [ "$_cancel_set" = 0 ] && _cancel_requested; then
    _cancel_set=1
    _progress cancel "requested by the client"
    _log "cancel requested - stopping after the current item"
    return 130
  fi
  return 0
}

CANCELLED=0
_cancel_abort() { CANCELLED=1; }
_vlog() { [ "${MVS_VERBOSE:-0}" = 1 ] && printf '[mvs] %s\n' "$*" >&2 || true; }

# ---------------------------------------------------------------- optional HTTP console
_http_available() {
  case "$MVS_HTTP_CHECK" in
    off) return 1 ;;
    on)  return 0 ;;
  esac
  if [ -n "$_mvs_http_state" ]; then
    [ "$_mvs_http_state" = 1 ]
    return $?
  fi
  if curl -s --max-time 2 -o /dev/null "http://$MVS_HOST:$MVS_HTTP/" 2>/dev/null; then
    _mvs_http_state=1; return 0
  fi
  _mvs_http_state=0
  _vlog "http console on $MVS_HOST:$MVS_HTTP is not reachable - running 3270-only"
  return 1
}

# ---------------------------------------------------------------- low level
act() { # act <action-string>; keeps the emulator's error text in MVS_LAST_ERROR
  local out
  if ! out=$(x3270if "$1" 2>&1); then
    _vlog "action failed: $1 ${out:+-> $out}"
    [ -n "${MVS_LAST_ERROR:-}" ] || MVS_LAST_ERROR="$out"
    return 1
  fi
  return 0
}

scrn() { x3270if ascii 2>/dev/null; }

# Poll the screen for a regex. No fixed sleeps.
_wait_pat() { # _wait_pat <ere> [timeout_ms]; case-insensitive, like the other screen tests
  local pat="$1" ms="${2:-5000}" i=0 lim=$(( ${2:-5000} / 50 ))
  while [ "$i" -lt "$lim" ]; do
    scrn | grep -qiE "$pat" && return 0
    sleep 0.05; i=$((i + 1))
  done
  return 1
}

# Wait until the screen changes from its current content (used for paging).
_wait_change() { # _wait_change [timeout_ms]
  local before after i=0 lim=$(( ${1:-8000} / 50 ))
  before=$(scrn | md5sum)
  while [ "$i" -lt "$lim" ]; do
    after=$(scrn | md5sum)
    [ "$after" != "$before" ] && { sleep 0.05; return 0; }
    sleep 0.05; i=$((i + 1))
  done
  return 1
}

# Wait for the host to release the keyboard (IND$FILE-safe, no screen matching).
_unlock() { act 'Wait(30,Unlock)'; }

# Screen states that mean "no TSO session here": the TK4- logo/logon panel
# ("Logon ===>", the credits line) or the empty logon prompt.
# How logoff is issued and how "we are logged off" is recognised. The default pattern is
# TK4-/TK5-shaped (Hercules banner, VTAM logon panel); sites with a different logon screen
# set LOGGED_OFF_PATTERN, and a site whose command is not LOGOFF sets LOGOFF_COMMAND.
MVS_LOGOFF_COMMAND=${MVS_LOGOFF_COMMAND:-LOGOFF}
LOGGED_OFF_PAT=${MVS_LOGGED_OFF_PATTERN:-'Logon ===>|CREDITS|ENTER USERID|IKJ56700A|Hercules Version|USERID ===>|Logon ==='}

# ---------------------------------------------------------------- emulator
session_start() {
  if [ -n "$MVS_ATTACH" ]; then
    # `mode = attach` without attach_port arrives here as 0: say what is missing instead of
    # trying to talk to port 0
    case "$MVS_ATTACH" in
      ''|0|*[!0-9]*)
        echo "attach mode needs a port: set attach_port in .mvs3270 or pass --attach PORT" >&2
        return 4 ;;
    esac
    _progress session "attach to script port $MVS_ATTACH"
    _mvs_port=$MVS_ATTACH
    export X3270PORT=$_mvs_port
    _mvs_attached=1
    # 8 s for the script port to answer (same as the PowerShell side). A blank screen is
    # still an answer: a blank 3270 is legal, and READY is mvs_login's business.
    local i=0 out
    while [ $i -lt 80 ]; do
      if out=$(scrn 2>/dev/null); then _mvs_started=1; return 0; fi
      sleep 0.1; i=$((i + 1))
    done
    echo "cannot talk to the emulator's script port $MVS_ATTACH (is it running with -scriptport?)" >&2
    return 4
  fi
  command -v s3270 >/dev/null 2>&1 || { echo "s3270 not found in PATH" >&2; return 4; }
  if [ "$MVS_SP" = 0 ]; then
    _mvs_port=$(( 4100 + (RANDOM % 700) ))
  else
    _mvs_port=$MVS_SP
  fi
  _progress session "connect $MVS_HOST:$MVS_PORT${MVS_TLS_NAME:+ (tls $MVS_TLS_NAME)}"
  local emu_log="$MVS_CACHE/emulator-$_mvs_port.log"
  local hostarg="$MVS_HOST"
  [ -n "$MVS_TLS_NAME" ] && hostarg="$MVS_HOST=$MVS_TLS_NAME"
  # -port takes the port and the host is ONE positional: "host=name" (the TLS name to
  # verify) must not be split into two arguments. Port 992 means TLS to x3270.
  local trace_args=()
  if [ "${MVS_EMULATOR_TRACE:-0}" = 1 ]; then
    # the IND$FILE exchange, for when a transfer fails and the screen says nothing useful
    trace_args=(-trace -tracefile "$MVS_CACHE/trace-$_mvs_port.log")
    _progress note "emulator trace: $MVS_CACHE/trace-$_mvs_port.log"
  fi
  s3270 -scriptport "$_mvs_port" -model "$MVS_MODEL" -port "$MVS_PORT" "$hostarg" \
        "${trace_args[@]}" >"$emu_log" 2>&1 &
  _mvs_pid=$!
  export X3270PORT=$_mvs_port
  local i=0
  while [ $i -lt 80 ]; do
    [ -n "$(scrn 2>/dev/null | tr -d ' \n')" ] && return 0
    # the emulator already gave up (bad host/port, TLS, ...): do not wait the full 4 s
    kill -0 "$_mvs_pid" 2>/dev/null || break
    sleep 0.05; i=$((i + 1))
  done
  # its own words are the interesting part: "Connection refused", a TLS complaint, ...
  local reason=""
  if [ -s "$emu_log" ]; then
    reason=$(grep -v '^[[:space:]]*$' "$emu_log" | tail -3 | tr '\n' '|' | sed -e 's/|$//' -e 's/  */ /g')
  fi
  echo "emulator did not open its script port $_mvs_port (tried ${hostarg}:$MVS_PORT model $MVS_MODEL)${reason:+: $reason} - its output is in $emu_log" >&2
  mvs_diag "emulator failed: ${reason:-unknown} (log $emu_log)"
  return 4
}

session_stop() {
  [ "$_mvs_started" = 1 ] || return 0
  if [ "$_mvs_attached" = 1 ]; then
    # never quit someone else's emulator
    unset X3270PORT
    _mvs_started=0
    return 0
  fi
  x3270if Quit >/dev/null 2>&1 || true
  [ -n "$_mvs_pid" ] && { sleep 0.1; kill "$_mvs_pid" 2>/dev/null; }
  [ -n "${MVS_OUT:-}" ] && rm -f "$MVS_OUT" "$MVS_OUT.f" 2>/dev/null
  _mvs_started=0
_mvs_logged_on=0
_mvs_attached=0
  return 0
}

# A transfer can take the whole connection down: the host drops the TLS session mid-transfer
# ("tls: recv: error 10054 ... forcibly closed", "disconnected"), and then every later Transfer
# fails with a bare "error" because there is no session any more. Recognise it so the run can
# skip that member, reconnect, and carry on.
_mvs_connection_lost() { # _mvs_connection_lost <reason>
  printf '%s' "${1:-}" | grep -qiE '10054|forcibly closed|connection reset|broken pipe|disconnected|not connected|socket'
}

# Drop the session and log on again (a dead s3270 cannot be talked to).
mvs_session_restart() {
  _vlog "restarting the session"
  [ "$_mvs_attached" = 1 ] && _mvs_connected=0
  x3270if Quit >/dev/null 2>&1 || true
  [ -n "$_mvs_pid" ] && { sleep 0.1; kill "$_mvs_pid" 2>/dev/null; }
  _mvs_started=0; _mvs_logged_on=0
  export -n X3270PORT 2>/dev/null || true
  unset X3270PORT 2>/dev/null || true
  mvs_login
}

# ---------------------------------------------------------------- logon/logoff
# Panels that mean "stop now": pressing Enter on these just burns logon attempts,
# and TSO counts them - enough of them and the userid is locked with
# "IKJ605I TSOLOGON TERMINATED. TOO MANY ATTEMPTS".
_login_fatal() {
  local s; s=$(scrn)
  case "$s" in
    *"TOO MANY ATTEMPTS"*|*"IKJ605I"*)
      MVS_LAST_ERROR="too many logon attempts - TSO terminated logon processing for $MVS_USER"; return 3 ;;
    *"IN USE"*|*"IKJ606I"*)
      MVS_LAST_ERROR="userid $MVS_USER is IN USE (stranded session - needs an IPL)"; return 3 ;;
    *"PASSWORD NOT AUTHORIZED"*|*"NOT AUTHORIZED TO USE TSO"*|*"NOT AUTHORIZED"*)
      MVS_LAST_ERROR="authentication failed for $MVS_USER (password rejected)"; return 3 ;;
    *"LOGON REJECTED"*|*"IKJ56425I"*)
      MVS_LAST_ERROR="logon rejected for $MVS_USER"; return 3 ;;
    *"ENTER LOGON OR LOGOFF"*)
      MVS_LAST_ERROR="TSO dropped back to the logon prompt - logon failed"; return 3 ;;
    *"INPUT NOT RECOGNIZED"*)
      MVS_LAST_ERROR="terminal is not accepting logon input (INPUT NOT RECOGNIZED) - a stranded TSO session probably holds the device; clear it with the console commands 'P TSO' then 'S TSO', or IPL"; return 3 ;;
  esac
  return 0
}

# The syslog page shows only the last ~22 lines by default; the form field
# "msgcount" asks for more, which is what makes this check reliable.
_host_log_has() { # _host_log_has <ere>
  _http_available || return 1
  curl -s --max-time 6 -X POST -d "msgcount=${MVS_LOG_LINES:-400}&norefresh=1" \
       "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog" 2>/dev/null \
    | tr -d '\000' | grep -aqE "$1"
}

# Is the userid logged on right now, or is the session stranded (no active terminal)?
_user_session_active() {
  _http_available || return 1
  curl -s --max-time 6 -X POST -d "msgcount=${MVS_LOG_LINES:-400}&norefresh=1" \
       "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog" 2>/dev/null | tr -d '\000' \
    | awk -v u="$MVS_USER" '
        index($0, "IEF125I " u) { on = 1 }
        index($0, "IEF126I " u) { on = 0 }
        END { exit(on ? 0 : 1) }'
}

_login_bail() { # _login_bail <code>; prints and records MVS_LAST_ERROR
  # the screen is not always conclusive; the console log usually is
  case "$MVS_LAST_ERROR" in
    *"IN USE"*)
      if _user_session_active; then
        MVS_LAST_ERROR="userid $MVS_USER already has a TSO session (logged on in another terminal?) - use attach mode (mode = attach, attach_port = ...) or log off that session"
      else
        MVS_LAST_ERROR="userid $MVS_USER is IN USE but no session looks active - stranded; clear it with 'P TSO' + 'S TSO' on the console"
      fi ;;
  esac
  if _host_log_has "IKJ605I.*$MVS_USER|TOO MANY ATTEMPTS.*$MVS_USER"; then
    MVS_LAST_ERROR="$MVS_LAST_ERROR (host log: IKJ605I TOO MANY ATTEMPTS - wait, or clear TSO with 'P TSO' + 'S TSO')"
  elif _host_log_has "IKT108I.*WAITING FOR RECONNECT"; then
    MVS_LAST_ERROR="$MVS_LAST_ERROR (host log: IKT108I waiting for reconnect - stranded session; clear it with 'P TSO' + 'S TSO' on the console, or IPL)"
  fi
  echo "$MVS_LAST_ERROR" >&2
  mvs_diag "logon failed: $MVS_LAST_ERROR"
  return "$1"
}

# TK5 (and any ISPF-on-logon setup) drops you into the ISPF primary option menu
# instead of a TSO command prompt. PF(3) leaves ISPF and lands on READY; LOGOFF only
# works from a command prompt, so both logon and logoff have to know about this.
_ispf_shown() { scrn 2>/dev/null | grep -qiE 'ISPF primary option menu|ISPF PARMS|PANEL +: ISP'; }

# Escape whatever panel we are on and get back to a command prompt, using only keys:
# ISPF/menus -> PF(3), a REENTER prompt -> Clear, everything else -> Enter (a few times).
# This is what logoff needs after a failed transfer has left a panel behind.
_escape_to_prompt() { # [max] -> 0 when at the prompt
  local i=0 max="${1:-6}"
  while [ "$i" -lt "$max" ]; do
    i=$((i + 1))
    scrn | grep -qiE "$MVS_READY_PATTERN" && return 0
    if scrn | grep -q 'REENTER'; then
      _clear_reenter || true
      continue
    fi
    if _ispf_shown; then
      _leave_ispf 2 || true
      scrn | grep -qiE "$MVS_READY_PATTERN" && return 0
      continue
    fi
    if scrn | grep -q "TSO Applications"; then
      act 'PF(3)'; _wait_pat "$MVS_READY_PATTERN" 4000 || true
      continue
    fi
    # a panel we do not know: PF(3) is the polite way out, Enter as a last resort
    if [ "$i" -le 2 ]; then act Clear; sleep 0.2; act Enter; else act 'PF(3)'; fi
    _wait_pat "$MVS_READY_PATTERN" 3000 || sleep 0.2
  done
  scrn | grep -qiE "$MVS_READY_PATTERN"
}

_leave_ispf() { # _leave_ispf [max] - PF(3) out of ISPF, return 0 when READY
  local i=0 max="${1:-3}" rc=1
  while [ "$i" -lt "$max" ]; do
    i=$((i + 1))
    _ispf_shown || { scrn | grep -qiE "$MVS_READY_PATTERN" && return 0; return 1; }
    _log "leaving ISPF (PF3)"
    act 'PF(3)'
    _wait_pat "READY|Option|ISPF|LOGON" 6000 || true
    scrn | grep -qiE "$MVS_READY_PATTERN" && return 0
    rc=0
  done
  scrn | grep -qiE "$MVS_READY_PATTERN" && return 0
  return "$rc"
}

# Walk from whatever panel we are on to a TSO READY prompt: paging markers ("***"),
# broadcasts and the TK4 menu need Enter, ISPF needs PF(3), and two identical screens
# in a row mean we are stuck.
# Run one token of the logon route.
_route_token() { # <token>; returns 1 for an unknown token
  local tok="${1,,}" n
  case "$tok" in
    enter|ent|e)   act Enter ;;
    clear|clr)     act Clear ;;
    attn|pa1)      act Attn ;;
    pa2)           act 'PA(2)' ;;
    tab)           act Tab ;;
    backtab|btab)  act BackTab ;;
    pf[0-9]|pf[0-9][0-9])
      n="${tok#pf}"
      [ "$n" -ge 1 ] && [ "$n" -le 24 ] || return 1
      act "PF($n)" ;;
    wait)          sleep 0.5 ;;
    wait:*)        sleep "$(awk -v m="${tok#wait:}" 'BEGIN{ m=m+0; if (m<=0) m=300; printf "%.3f", m/1000 }')" ;;
    type:*)        act "String(\"${1#*:}\")" ;;
    "")            return 0 ;;
    *)             return 1 ;;
  esac
  return 0
}

# Execute MVS_LOGON_ROUTE (comma-separated). Stops early if a command prompt appears.
_route_run() {
  [ -n "${MVS_LOGON_ROUTE:-}" ] || return 0
  local tok rest="${MVS_LOGON_ROUTE},"
  while [ -n "$rest" ]; do
    tok="${rest%%,*}"
    rest="${rest#*,}"
    tok="$(printf '%s' "$tok" | sed -e 's/^ *//' -e 's/ *$//')"
    [ -n "$tok" ] || continue
    if ! _route_token "$tok"; then
      _log "logon route: ignoring unknown step '$tok'"
      continue
    fi
    _vlog "route: $tok"
    # let the panel settle, but do not waste time if READY is already there
    _wait_change 400 || sleep 0.2
    scrn | grep -qiE "$MVS_READY_PATTERN" && return 0
  done
  return 0
}

# Walk from whatever panel we are on to a TSO command prompt. The explicit route (if any)
# runs first; everything else is inferred, because a panel that needs one Enter today gets
# an extra broadcast line tomorrow.
_reach_ready() {
  local i=0 cur prev="" same=0 rc limit="${MVS_LOGON_ENTER_LIMIT:-3}"
  _route_run
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    cur=$(scrn)
    printf '%s' "$cur" | grep -qiE "$MVS_READY_PATTERN" && return 0
    _login_fatal; rc=$?
    [ "$rc" != 0 ] && return "$rc"
    if _ispf_shown; then
      _leave_ispf 3 && return 0
      continue
    fi
    if printf '%s' "$cur" | grep -q "TSO Applications"; then
      act 'PF(3)'; _wait_pat "READY" 6000 || true
      continue
    fi
    if printf '%s' "$cur" | grep -qE '^ *\*\*\* *$'; then    # more welcome/broadcast text
      act Enter
      _wait_pat "READY|\*\*\*|ISPF|LOGON|PASSWORD" 6000 || true
      continue
    fi
    if [ -n "$prev" ] && [ "$cur" = "$prev" ]; then
      same=$((same + 1))
    else
      same=0
    fi
    if [ "$same" -ge "$limit" ]; then
      MVS_LAST_ERROR="unexpected screen while reaching READY (no progress after $((limit + 1)) Enters)"
      if [ -z "${MVS_LOGON_ROUTE:-}" ]; then
        MVS_LAST_ERROR="$MVS_LAST_ERROR - if this panel needs a specific key, set logon_route \
(e.g. logon_route = enter,enter,pf3) in .mvs3270"
      fi
      return 4
    fi
    prev="$cur"
    act Enter
    _wait_change 3000 || sleep 0.3
  done
  MVS_LAST_ERROR="did not reach TSO READY (ready_pattern='$MVS_READY_PATTERN'; set logon_route or ready_pattern in .mvs3270 if this system needs a specific sequence)"
  return 4
}

_mvs_creds_sent=0

# ---------------------------------------------------------------- login script
# One action per line; the rest of the line after the first ':' is the argument, so
# "type:LOGON APPLID(TSOX)" needs no quoting. '#' starts a comment.
_login_subst() { # ${USER} ${PASS} ${APPLID} ${HOST} (case-insensitive)
  local t="$1"
  t=${t//\$\{USER\}/$MVS_USER}
  t=${t//\$\{USERID\}/$MVS_USER}
  t=${t//\$\{PASS\}/$MVS_PASS}
  t=${t//\$\{PASSWORD\}/$MVS_PASS}
  t=${t//\$\{APPLID\}/$MVS_APPLID}
  t=${t//\$\{HOST\}/$MVS_HOST}
  printf '%s' "$t"
}

_login_profile_lines() { # <profile> -> script lines on stdout
  case "$1" in
    tk4|tsoe)
      cat <<'PROFILE'
wait:IKJ56700A|ENTER USERID|Logon ===>
type:${USER}
enter
wait:PASSWORD
type:${PASS}
enter
wait:READY|ISPF|TSO Applications|BROADCAST
PROFILE
      ;;
    tk5)
      cat <<'PROFILE'
wait:IKJ56700A|ENTER USERID|Logon ===>
type:${USER}
enter
wait:PASSWORD
type:${PASS}
enter
wait:READY|ISPF|TSO Applications|BROADCAST
PROFILE
      ;;
    vtam_applid)
      cat <<'PROFILE'
wait:VTAM|Logon ===>|USS|TSO
type:LOGON APPLID(${APPLID})
enter
wait:IKJ56700A|ENTER USERID|PASSWORD|Logon
type:${USER}
enter
wait:PASSWORD
type:${PASS}
enter
wait:READY|ISPF|TSO Applications|BROADCAST
PROFILE
      ;;
    *) return 1 ;;
  esac
}

_login_script_source() { # prints the script to use, nothing when there is none
  if [ -n "$MVS_LOGIN_SCRIPT" ] && [ -r "$MVS_LOGIN_SCRIPT" ]; then
    sed -e 's/[[:space:]]*#.*$//' -e 's/[[:space:]]*$//' "$MVS_LOGIN_SCRIPT" | grep -v '^$'
    return 0
  fi
  if [ -n "$MVS_LOGIN_PROFILE" ] && [ "$MVS_LOGIN_PROFILE" != none ]; then
    _login_profile_lines "$MVS_LOGIN_PROFILE" || _log "login: unknown profile '$MVS_LOGIN_PROFILE'"
    return 0
  fi
  return 1
}

_login_have_script() { _login_script_source >/dev/null 2>&1 && [ -n "$(_login_script_source 2>/dev/null)" ]; }

# Execute one script line. Returns 0 ok, 1 failed (step text in MVS_LAST_ERROR).
_login_action() { # <line> <step-number>
  local line="$1" n="$2" verb arg rc
  verb="${line%%:*}"
  case "$line" in
    *:*) arg="${line#*:}" ;;
    *)   arg="" ;;
  esac
  case "${verb,,}" in
    wait)
      # wait:<regex> or wait:<ms> or wait:<regex>:<ms>
      local pat="$arg" ms="$MVS_LOGIN_TIMEOUT"
      if printf '%s' "$arg" | grep -qE '^[0-9]+$'; then
        sleep "$(awk -v m="$arg" 'BEGIN{printf "%.1f", m/1000}')"
        return 0
      fi
      if printf '%s' "$arg" | grep -qE '^.+:[0-9]+$'; then
        ms="${arg##*:}"
        pat="${arg%:*}"
      fi
      pat=$(_login_subst "$pat")
      if _wait_pat "$pat" "$ms"; then
        return 0
      fi
      MVS_LAST_ERROR="login script step $n: nothing matched /$pat/ within ${ms}ms"
      return 1
      ;;
    sleep)
      sleep "$(awk -v m="${arg:-500}" 'BEGIN{printf "%.1f", m/1000}')"
      return 0
      ;;
    type)
      arg=$(_login_subst "$arg")
      case "$arg" in *'$MVS_PASS'*) _mvs_creds_sent=1 ;; esac
      # the substitution above makes ${PASS} literal text; detect it before substituting
      act "String(\"$arg\")"
      return 0
      ;;
    field)
      # field:<row>,<col>:<text>
      local pos="${arg%%:*}" text="${arg#*:}"
      local row="${pos%%,*}" col="${pos##*,}"
      text=$(_login_subst "$text")
      act "MoveCursor($row,$col)"
      act "String(\"$text\")"
      return 0
      ;;
    enter|ent|e)  act Enter ;;
    clear|clr)    act Clear ;;
    attn|pa1)     act Attn ;;
    pa2)          act 'PA(2)' ;;
    tab)          act Tab ;;
    backtab|btab) act BackTab ;;
    pf[0-9]|pf[0-9][0-9])
      local pn="${verb#pf}"
      [ "$pn" -ge 1 ] && [ "$pn" -le 24 ] || { MVS_LAST_ERROR="login script step $n: bad key '$line'"; return 1; }
      act "PF($pn)" ;;
    *)
      MVS_LAST_ERROR="login script step $n: unknown action '$line'"
      return 1
      ;;
  esac
  return 0
}

_login_script_run() {
  local n=0 line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    n=$((n + 1))
    if ! _login_action "$line" "$n"; then
      mvs_diag "$MVS_LAST_ERROR"
      return 1
    fi
    _vlog "login step $n: $line"
    # ${PASS} means credentials were sent: a later failure must still log off
    case "$line" in *'${PASS}'*|*'${PASSWORD}'*) _mvs_creds_sent=1 ;; esac
  done < <(_login_script_source)
  return 0
}

mvs_login() {
  [ "$_mvs_started" = 1 ] && return 0
  session_start || return 4
  if [ "$_mvs_attached" = 1 ]; then
    # borrowed session: do not log on, just find TSO READY
    local i
    for i in 1 2 3; do
      scrn | grep -qiE "$MVS_READY_PATTERN" && { _mvs_logged_on=1; return 0; }
      act 'PF(3)'; sleep 0.3
    done
    mvs_ready
    if scrn | grep -qiE "$MVS_READY_PATTERN"; then
      _mvs_logged_on=1; return 0
    fi
    MVS_LAST_ERROR="attached session is not at TSO READY - log on (and reach READY) in that emulator first"
    _login_bail 4 || return $?
  fi
  _mvs_started=1
  _mvs_creds_sent=0
  MVS_LAST_ERROR=""
  local rc

  # A login script (or a profile) replaces the built-in flow entirely: the path from
  # "terminal connected" to TSO is site-specific, and some systems ask for a VTAM command
  # before they even show a TSO logon panel.
  if _login_have_script; then
    _log "login: running the login script/profile"
    if ! _login_script_run; then
      [ "$_mvs_creds_sent" = 1 ] && _mvs_logged_on=1
      _login_bail 4; return $?
    fi
    if ! scrn | grep -qiE "$MVS_READY_PATTERN"; then
      local rcs
      _reach_ready; rcs=$?
      if [ "$rcs" != 0 ]; then
        [ "$_mvs_creds_sent" = 1 ] && _mvs_logged_on=1
        _login_bail "$rcs"; return $?
      fi
    fi
    _mvs_login_ts=$(date +%H.%M.%S)
    _progress logon "$MVS_USER"
    _mvs_logged_on=1
    return 0
  fi

  act Clear
  _wait_pat "IKJ56700A|Logon|ENTER USERID" 5000 || true

  act "String(\"$MVS_USER\")"; act Enter
  _wait_pat "PASSWORD|TSO Applications|IKJ|Welcome" 8000 || true
  _login_fatal; rc=$?
  if [ "$rc" != 0 ]; then _login_bail "$rc"; return $?; fi

  if scrn | grep -q "PASSWORD"; then
    act "String(\"$MVS_PASS\")"; act Enter
    _mvs_creds_sent=1
    # wait for a meaningful panel instead of blindly sleeping
    _wait_pat "TSO Applications|Welcome to the TSO|BROADCAST|NOT AUTHORIZED|IN USE|LOGON REJECTED|TOO MANY|ENTER LOGON|IKJ56410I" 8000 || true
    _login_fatal; rc=$?
  if [ "$rc" != 0 ]; then _login_bail "$rc"; return $?; fi
  fi

  # Welcome banner / fortune cookie / broadcast / TK4 menu / ISPF: reach READY.
  local rc2
  _reach_ready; rc2=$?
  if [ "$rc2" != 0 ]; then
    # the password was accepted, so a TSO session exists: let the cleanup try to log off
    # (mvs_logoff knows how to back out of ISPF/menus) instead of leaving it stranded
    if [ "${_mvs_creds_sent:-0}" = 1 ]; then
      _mvs_logged_on=1
      _vlog "credentials were accepted: the session exists, logoff will be attempted"
    fi
    _login_bail "$rc2"; return $?
  fi

  _mvs_login_ts=$(date +%H.%M.%S)
  _progress logon "$MVS_USER"
  if ! scrn | grep -qiE "$MVS_READY_PATTERN"; then
    act 'PF(3)'
    _wait_pat "$MVS_READY_PATTERN" 5000 || true
  fi
  if ! scrn | grep -qiE "$MVS_READY_PATTERN"; then
    act 'PF(3)'
    if ! _wait_pat "$MVS_READY_PATTERN" 5000; then
      MVS_LAST_ERROR="did not reach TSO READY (ready_pattern='$MVS_READY_PATTERN')"
      _mvs_logged_on=1          # we are logged on; let the cleanup log off
      _login_bail 4; return $?
    fi
  fi
  _mvs_logged_on=1
  return 0
}

# The syslog page is a rolling window (old lines scroll out), so counting lines is
# unreliable. Instead require a LOGGED OFF line whose time is >= the time of our logon.
_mvs_login_ts=""

_verify_logoff_log() { # poll the host log, up to ~6 s (skipped without the HTTP console)
  _http_available || return 1
  local i=0 ts="${_mvs_login_ts:-00.00.00}"
  while [ "$i" -lt 24 ]; do
    if curl -s --max-time 5 -X POST -d "msgcount=${MVS_LOG_LINES:-400}&norefresh=1" \
         "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog" 2>/dev/null \
         | tr -d '\000' \
         | awk -v u="$MVS_USER" -v ts="$ts" '
             match($0, /[0-9][0-9]\.[0-9][0-9]\.[0-9][0-9]/) {
               t = substr($0, RSTART, RLENGTH)
               if (index($0, "IEF126I " u) && t >= ts) { found = 1 }
             }
             END { exit(found ? 0 : 1) }'; then
      return 0
    fi
    sleep 0.25; i=$((i + 1))
  done
  return 1
}

mvs_logoff() {
  _vlog "logoff: started=$_mvs_started logged_on=${_mvs_logged_on:-0} creds=${_mvs_creds_sent:-0}"
  [ "$_mvs_started" = 1 ] || return 0
  if [ "$_mvs_attached" = 1 ]; then
    # leave the borrowed session logged on and tidy: a fresh READY prompt
    mvs_ready
    _vlog "attached session left logged on (by design)"
    return 0
  fi
  # nothing was established (failed logon): there is no session to end, and no
  # LOGGED OFF line will ever appear - don't pretend to verify one.
  if [ "${_mvs_logged_on:-0}" != 1 ]; then
    _vlog "no TSO session was established - skipping logoff"
    act Clear; sleep 0.1
    _mvs_started=1
    return 0
  fi

  # The host log is authoritative and fast when the HTTP console is available; the screen
  # is the fallback (and the only signal in a 3270-only setup), so give it more time then.
  local screen_wait=2000
  _http_available || screen_wait=4000

  _logoff_attempt() { # one escape + LOGOFF round; 0 when the logoff is confirmed
    _clear_reenter || true
    # a failed transfer can leave any panel behind, and LOGOFF typed into a panel is
    # silently ignored - so escape first, whatever we are looking at
    if ! scrn | grep -qiE "$MVS_READY_PATTERN"; then
      _escape_to_prompt 6 || true
    fi
    act Clear; sleep 0.1
    act Enter; sleep 0.2
    if ! scrn | grep -qiE "$MVS_READY_PATTERN"; then
      _escape_to_prompt 4 || true
    fi
    act "String(\"$MVS_LOGOFF_COMMAND\")"
    act Enter
    sleep 0.3
    if _verify_logoff_log; then return 0; fi
    if _wait_pat "$LOGGED_OFF_PAT" "$screen_wait"; then return 0; fi
    # not logged off: some sites answer LOGOFF with a confirmation ("LOGOFF? ENTER Y")
    if scrn | grep -qiE 'ENTER Y|ARE YOU SURE|CONFIRM'; then
      act "String(\"Y\")"; act Enter; sleep 0.5
      if _verify_logoff_log; then return 0; fi
      if _wait_pat "$LOGGED_OFF_PAT" "$screen_wait"; then return 0; fi
    fi
    return 1
  }

  local ok=0
  act Attn                     # abort a pending IND$FILE, if any
  if _logoff_attempt; then ok=1; fi
  if [ "$ok" = 0 ]; then
    _vlog "logoff: retrying after another escape"
    if _logoff_attempt; then ok=1; fi
  fi

  _mvs_logged_on=0
  if [ "$ok" = 1 ]; then
    _progress logoff "$MVS_USER"
    _vlog "logoff confirmed"
    return 0
  fi

  # Nothing confirmed: say it in the log the client shows, not only on stderr. A userid left
  # logged on is worth a warning the user actually sees.
  _log_screen
  _progress fail "logoff $MVS_USER not confirmed - the userid may still be logged on"
  mvs_diag "logoff of $MVS_USER could not be confirmed (screen in $MVS_LOG)"
  if _http_available; then
    echo "WARNING: $MVS_USER may still be logged on - check for a stranded session" >&2
  else
    echo "WARNING: logoff could not be verified (no host console) - if the userid is now IN USE, clear it on the console or wait for the TSO timeout" >&2
  fi
  return 0
}

mvs_ready() { # force a freshly painted READY prompt with a real input field
  act Clear; sleep 0.1
  act Enter
  _wait_pat "$MVS_READY_PATTERN" 5000 || true
}

_page_loop() { # collects paged output; writes to $1, echoes the page count
  local outfile="$1" page=0 out marker
  : > "$outfile"
  while [ "$page" -lt 60 ]; do
    page=$((page + 1))
    out=$(scrn | sed -e 's/[[:space:]]*$//')
    marker=$(printf '%s\n' "$out" | grep -cE '^ *\*\*\* *$')
    printf '%s\n' "$out" \
      | grep -vE '^ *$|^ *READY *$|^ *\*\*\* *$' >> "$outfile"
    [ "$marker" -eq 0 ] && break
    act Enter
    _unlock || _wait_pat "\*\*\*|READY" 10000 || true
    _wait_pat "\*\*\*|READY" 10000 || true
    [ -n "${MVS_PAGE_DELAY:-}" ] && sleep "$MVS_PAGE_DELAY"
  done
  echo "$page"
}

_clear_reenter() { # answer a "REENTER -" prompt, leaving a command prompt behind
  scrn | grep -q "REENTER" || return 1
  _log "TSO rejected the last command (REENTER) - clearing"
  act Clear; sleep 0.2; act Enter
  _wait_pat "$MVS_READY_PATTERN" 5000 || true
  return 0
}

mvs_tso() { # mvs_tso <command>; paged output lands in $MVS_OUT
  mvs_login || return $?
  _progress tso "$1"
  mvs_ready
  act "String(\"$1\")"
  act Enter
  _unlock || _wait_pat "\*\*\*|READY|INVALID|NOT |IKJ" 20000 || true
  _wait_pat "\*\*\*|READY|INVALID|NOT |IKJ" 20000 || true
  MVS_OUT=$(mktemp)
  local pages
  pages=$(_page_loop "$MVS_OUT")
  _clear_reenter || true
  grep -vF "$1" "$MVS_OUT" > "$MVS_OUT.f" 2>/dev/null && mv "$MVS_OUT.f" "$MVS_OUT"
  _vlog "tso: $pages page(s)"
  return 0
}

mvs_tso_long() { # mvs_tso_long <command>; output lands in $MVS_OUT
  local text="$1" chunk="" word width="${MVS_TSO_WIDTH:-68}"
  mvs_login || return $?
  mvs_ready
  local -a words=()
  read -r -a words <<<"$text"
  local i=0
  while [ "$i" -lt "${#words[@]}" ]; do
    word="${words[$i]}"
    if [ -z "$chunk" ]; then
      chunk="$word"
    elif [ $(( ${#chunk} + 1 + ${#word} )) -le "$width" ]; then
      chunk="$chunk $word"
    else
      act "String(\"$chunk\")"; act Enter
      _wait_pat "REENTER|READY|\\*\\*\\*" 15000 || true
      chunk="$word"
    fi
    i=$((i + 1))
  done
  [ -n "$chunk" ] && { act "String(\"$chunk\")"; act Enter; }
  # a rejected line leaves TSO at "REENTER -": clear it, or the next command is eaten
  if scrn | grep -q "REENTER"; then
    MVS_LAST_ERROR="TSO rejected the command (REENTER)"
    act Clear; sleep 0.2; act Enter
    _wait_pat "$MVS_READY_PATTERN" 5000 || true
    MVS_OUT=$(mktemp); scrn > "$MVS_OUT"
    return 1
  fi
  _unlock || _wait_pat "REENTER|READY|\\*\\*\\*|INVALID|NOT |IKJ" 20000 || true
  _wait_pat "REENTER|READY|\\*\\*\\*|INVALID|NOT |IKJ" 20000 || true
  MVS_OUT=$(mktemp)
  _page_loop "$MVS_OUT" >/dev/null
  grep -vF "$chunk" "$MVS_OUT" > "$MVS_OUT.f" 2>/dev/null && mv "$MVS_OUT.f" "$MVS_OUT"
  return 0
}

mvs_tso_ok() {
  mvs_tso "$1" || return 1
  if grep -qiE "ALREADY EXISTS|NOT FOUND|INVALID|COMMAND NOT|NOT AUTHORIZED|FAILED|IKJ5[0-9]+I .*(ERROR|NOT)" "$MVS_OUT" 2>/dev/null; then
    MVS_LAST_ERROR=$(grep -iE "ALREADY EXISTS|NOT FOUND|INVALID|NOT AUTHORIZED|FAILED" "$MVS_OUT" | head -1)
    return 1
  fi
  return 0
}

_xfer_detail() { # one line: what the screen and the emulator log say right now
  local screen emul
  # the screen first, unfiltered: "READY" alone means the host never saw the request
  screen=$(scrn 2>/dev/null | grep -v '^[[:space:]]*$' | tail -6 | tr '\n' '/' | tr -s ' ')
  emul=$(grep -v '^[[:space:]]*$' "$MVS_CACHE/emulator-$_mvs_port.log" 2>/dev/null | tail -4 | tr '\n' '/' | tr -s ' ')
  local out=""
  [ -n "$screen" ] && out="screen: ${screen%/}"
  [ -n "$emul" ] && out="${out:+$out; }emulator: ${emul%/}"
  printf '%s' "${out:0:600}"
}

_xfer_dump() { # the full picture into the log, once
  {
    printf '--- transfer failure (%s) ---\n' "$(date '+%F %T')"
    printf 'action: %s\n' "$1"
    printf 'screen:\n'; scrn 2>/dev/null | sed -e 's/[[:space:]]*$//'
    printf 'emulator log:\n'; tail -20 "$MVS_CACHE/emulator-$_mvs_port.log" 2>/dev/null
    if [ -f "$MVS_CACHE/trace-$_mvs_port.log" ]; then
      printf 'trace (last 40):\n'; tail -40 "$MVS_CACHE/trace-$_mvs_port.log" 2>/dev/null
    fi
    printf '--- end ---\n'
  } >> "$MVS_LOG" 2>/dev/null
}

xfer_get() { # xfer_get <DS(MEM)> <localfile>
  local host="$1" local="$2"
  _progress get "$host"
  mvs_ready
  local attempt=0 ok=
  while :; do
    rm -f "$local"    # IND$FILE defaults to Exist=keep; an existing (mktemp) file fails
    if act "Transfer(Direction=receive,\"HostFile='$host'\",LocalFile=$local,Mode=ascii,Cr=remove,Exist=replace)"; then
      ok=1; break
    fi
    attempt=$((attempt+1))
    [ "$attempt" -ge 2 ] && break
    # a failed transfer can leave a panel behind, and then every later transfer says just
    # "error": get back to the command prompt and try once more
    _progress note "retrying $host after a failed transfer"
    _log "transfer of $host failed (${MVS_LAST_ERROR:-error}); escaping and retrying"
    MVS_LAST_ERROR=""
    _escape_to_prompt >/dev/null 2>&1 || mvs_ready
  done
  if [ -z "$ok" ]; then
    _xfer_dump "Transfer(Direction=receive,HostFile='$host',LocalFile=$local,...)"
    local why; why=$(_xfer_detail)
    MVS_LAST_ERROR="${MVS_LAST_ERROR:-Transfer failed}${why:+ - $why}"
    _log "transfer of $host failed: ${MVS_LAST_ERROR}"
    return 1
  fi
  # do not hand a half-written file to the caller: wait until the size stops moving
  local a b i=0
  a=$(stat -c %s "$local" 2>/dev/null || echo 0)
  while [ "$i" -lt 40 ]; do
    sleep 0.025
    b=$(stat -c %s "$local" 2>/dev/null || echo 0)
    [ "$b" = "$a" ] && break
    a="$b"; i=$((i+1))
  done
  return 0
}

xfer_put() { # xfer_put <DS(MEM)> <localfile> [extra options]
  local host="$1" local="$2" extra="${3:-}"
  _progress put "$host"
  mvs_ready
  act "Transfer(Direction=send,\"HostFile='$host'\",LocalFile=$local,Mode=ascii,Cr=remove,Exist=replace${extra:+,$extra})"
}

# ---------------------------------------------------------------- console (8038)
mvs_console() { # MVS console command; "/" prefix = guest OS, no prefix = Hercules
  if ! _http_available; then
    echo "the Hercules HTTP console ($MVS_HOST:$MVS_HTTP) is not reachable - console commands need it" >&2
    return 2
  fi
  curl -s --max-time 15 -X POST --data-urlencode "command=$1" \
       "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog" 2>/dev/null \
    | tr -d '\000' | sed -e 's/<[^>]*>//g' \
    | grep -aE '(HH[CF]|IEE|IEA|IEF|IEC|IST|IKJ|IKT|IRA|IAT|\$HASP)' \
    | grep -av '^HHC00008I'
}

# ---------------------------------------------------------------- project file discovery
# Walk up from the cwd for .mvs3270 / .mvs3270rc - the same rule the Neovim plugin uses,
# so `mvs export` inside a project directory needs no --config argument.
mvs_find_config() {
  local dir="${1:-$PWD}"
  while :; do
    local name
    for name in .mvs3270 .mvs3270rc; do
      [ -r "$dir/$name" ] && { printf '%s' "$dir/$name"; return 0; }
    done
    [ "$dir" = "/" ] && return 1
    dir=$(dirname "$dir")
  done
}

# ---------------------------------------------------------------- stuck-userid recovery
# A TSO session whose terminal disappears (closed window, killed emulator, a plugin run
# that died mid-panel) stays "WAITING FOR RECONNECT" and the userid answers "IN USE"
# from then on. TSO cannot be cancelled from JES2 in that state ($C says NON-CANCELABLE);
# the fix is to stop the TCAS address space and start it again:
#
#   P TSO      -> IKT010D  n USERS ACTIVE, REPLY 'SIC' OR 'FSTOP'
#   R nn,SIC   -> sessions are ended (may ask again: IKT012D 'U' OR 'DUMP')
#   S TSO      -> TCAS ACCEPTING LOGONS
#
# All of it goes through the Hercules HTTP console, so it needs no 3270 session -
# which matters, because we cannot log on to do it.
_con() { # _con <console command>; prints the console reply
  _http_available || { echo "the Hercules console ($MVS_HOST:$MVS_HTTP) is not reachable" >&2; return 2; }
  curl -s --max-time 15 -X POST --data-urlencode "command=$1" \
       "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog" 2>/dev/null \
    | tr -d '\000' | sed -e 's/<[^>]*>//g'
}

_reply_id() { # _reply_id <console text> -> the "nn" of the last outstanding WTOR
  printf '%s\n' "$1" | grep -oE '\*[0-9]{2} IKT[0-9]{3}D' | tail -1 | tr -d '* ' | cut -c1-2
}

_reply_kind() { # _reply_kind <console text> -> IKT010D | IKT001D | IKT012D
  printf '%s\n' "$1" | grep -oE 'IKT[0-9]{3}D' | tail -1
}

# Answer every outstanding TSO WTOR until there are none: SIC for "USERS ACTIVE",
# U for the termination prompt. Returns non-zero if a prompt survives ten rounds.
_recover_answers() { # [sic|fstop] - how to answer "USERS ACTIVE" (default sic)
  local mode="${1:-sic}"
  local i=0 out id kind
  while [ "$i" -lt 10 ]; do
    i=$((i + 1))
    out=$(_con '/D R')                 # operator display: outstanding replies
    id=$(_reply_id "$out")
    [ -z "$id" ] && return 0
    kind=$(_reply_kind "$out")
    case "$kind" in
      IKT012D) _vlog "reply $id: U (termination)"; _con "/R $id,U" >/dev/null ;;
      # at START time a session that is only waiting for its terminal reconnects to the new
      # TCAS; SIC lets it, FSTOP discards it - which is the whole point of recover
      IKT001D)
        if [ "$mode" = fstop ]; then
          _vlog "reply $id: FSTOP (start)"; _con "/R $id,FSTOP" >/dev/null
        else
          _vlog "reply $id: SIC (start)"; _con "/R $id,SIC" >/dev/null
        fi ;;
      *)       _vlog "reply $id: SIC ($kind)";     _con "/R $id,SIC" >/dev/null ;;
    esac
    sleep 2
  done
  return 1
}

# The syslog is the reliable place to see "TSO ENDED" / "TCAS INITIALIZED": the reply to
# /D A,L shows a summary line, not the messages.
_console_log() { # _console_log [lines]
  curl -s --max-time 10 "http://$MVS_HOST:$MVS_HTTP/cgi-bin/tasks/syslog?msgcount=${1:-80}&norefresh=1" 2>/dev/null \
    | tr -d '\000' | sed -e 's/<[^>]*>//g'
}

_wait_tso_up() { # <seconds>: poll until the TSO started task is active again
  local i=0 limit="${1:-20}"
  while [ "$i" -lt "$limit" ]; do
    i=$((i + 1))
    _tso_active && return 0
    sleep 1
  done
  return 1
}

# The console POST returns the page tail, which still contains yesterday's messages, so
# everything here looks only at the lines *after* the command echo.
_console_reply() { # <command> -> just the reply
  _con "$1" | awk '
    /input entered for console/ { start = NR; next }
    { line[NR] = $0 }
    END { for (i = start + 1; i <= NR; i++) print line[i] }'
}

_tso_active() { # is the TSO started task up? (the "MAX VTAM TSO USERS" counter remains
                # after the task ends, so it is not a liveness signal)
  _console_reply '/D A,L' | grep -qE '^/ *TSO +TSO|^ *TSO +TSO +STEP'
}

# Counts of the display are the only reliable "is anyone still on" signal: a session in
# WAITING FOR RECONNECT survives a TCAS restart by reconnecting to the new one.
_tso_user_count() {
  _console_reply '/D A,L' | sed -n 's/^\/* *0*\([0-9][0-9]*\) TIME SHARING USERS.*/\1/p' | tail -1
}

_log_lines() { _console_log 500 | wc -l; }

_wait_log_since() { # <marker> <regex> <seconds>
  local marker="$1" re="$2" secs="$3" i=0
  while [ "$i" -lt "$secs" ]; do
    i=$((i + 1))
    { _console_log 500 | awk -v m="$marker" 'NR > m' | grep -qE "$re"; } && return 0
    sleep 1
  done
  return 1
}

mvs_recover() { # stop and restart the TSO/TCAS started task (ends stranded sessions)
  if ! _http_available; then
    echo "recover needs the Hercules console (http in .mvs3270)" >&2
    return 2
  fi
  local attempt marker users
  for attempt in 1 2 3; do
    _vlog "recover: attempt $attempt"
    marker=$(_log_lines)
    _con '/P TSO' >/dev/null 2>&1
    sleep 1
    if ! _recover_answers; then
      echo "TSO did not accept a reply - check the console at http://$MVS_HOST:$MVS_HTTP/" >&2
      return 1
    fi
    _wait_log_since "$marker" 'IEF404I TSO|\$HASP395 TSO|TCAS TERMINATION COMPLETE' 30 || true

    marker=$(_log_lines)
    _con '/S TSO' >/dev/null 2>&1
    sleep 2
    _recover_answers fstop >/dev/null 2>&1 || true
    _wait_log_since "$marker" 'IKT005I|IKT007I|TCAS IS INITIALIZED' 30 || true

    users=$(_tso_user_count)
    [ -z "$users" ] && users=0
    if [ "$users" = 0 ] && _tso_active; then
      echo "TSO restarted - logon should work now"
      return 0
    fi
    _vlog "recover: $users session(s) still attached, trying again"
    sleep 2
  done
  echo "TSO is up but $users session(s) are still attached - check the console at http://$MVS_HOST:$MVS_HTTP/" >&2
  return 1
}

# ---------------------------------------------------------------- dataset allocation
# `put`/`sync` only write into datasets that exist, so a new one has to be catalogued first.
# The only path that works through RAKF here is a TSO ALLOCATE (a IEFBR14 job is rejected by
# the card reader), and the TSO on TK5 accepts a **subset** of the ALLOCATE keywords:
# SPACE, TRACKS, DIR, BLKSIZE work; LRECL, RECFM, DSORG(PO) and LIKE are answered with
# "INVALID KEYWORD". So the full command is tried first and a reduced one after it - the
# caller is told when the DCB could not be set completely.
# Allocate through a JCL job: needed when the TSO in front of us cannot express the DCB
# (TK5 rejects RECFM/LRECL with "INVALID KEYWORD", and a TSO command cannot be continued
# onto a second line). A job card has no such limits.
#
# The JCL has to live on the host, so a member of an existing PDS is the carrier:
#   MVS_ALLOC_CARRIER, else the first PDS in the mirror manifest, else a well known one.
# A carrier must be able to hold 80-byte JCL: a PO dataset with RECFM=FB, LRECL=80. A load
# library looks like a PDS and is not one for this purpose ("RECORD LENGTH ... NOT 80").
_alloc_carrier_ok() { # <ds>
  mvs_tso "LISTDS '$1'" >/dev/null 2>&1 || return 1
  grep -q -- '--RECFM' "$MVS_OUT" || return 1
  grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56' "$MVS_OUT" && return 1
  local attrs recfm lrecl blksize dsorg
  attrs=$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print; exit}' "$MVS_OUT")
  recfm=$(printf '%s' "$attrs" | awk '{print $1}')
  lrecl=$(printf '%s' "$attrs" | awk '{print $2}')
  blksize=$(printf '%s' "$attrs" | awk '{print $3}')
  dsorg=$(printf '%s' "$attrs" | awk '{print $4}')
  [ "$dsorg" = PO ] || return 1
  printf '%s' "$recfm" | grep -qE '^FB?$' || return 1
  [ "$lrecl" = 80 ] || return 1
  return 0
}

_alloc_carrier() {
  local cand
  if [ -n "${MVS_ALLOC_CARRIER:-}" ]; then
    printf '%s' "$MVS_ALLOC_CARRIER"; return 0
  fi
  # a PDS from the mirror manifest, if it still exists (it may have been deleted on the host)
  if [ -n "${MVS_MANIFEST:-}" ] && [ -s "$MVS_MANIFEST" ]; then
    local name
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      if _alloc_carrier_ok "$name"; then
        printf '%s' "$name"
        return 0
      fi
    done <<<"$(grep -oE '\{"name": "[^"]+", "kind": "PO"' "$MVS_MANIFEST" \
                | sed -E 's/.*"name": "([^"]+)".*/\1/' | head -12)"
  fi
  for cand in "$MVS_USER.PRACTICE.JCL" "$MVS_USER.JCL" "$MVS_USER.CNTL" "HERC01.PRACTICE.JCL"; do
    if _alloc_carrier_ok "$cand"; then printf '%s' "$cand"; return 0; fi
  done
  return 1
}

_alloc_via_jcl() { # <ds> <recfm> <lrecl> <blksize> <space> <dir|""> <jobname>
  local ds="$1" recfm="$2" lrecl="$3" blksize="$4" space="$5" dir="$6" job="$7"
  local carrier; carrier=$(_alloc_carrier) || {
    echo "alloc: no carrier PDS to submit the allocation JCL from (set MVS_ALLOC_CARRIER)" >&2
    return 1
  }
  local member; member="A$(date +%N | cut -c1-6)"
  # a batch job has no default volume, so a NEW dataset needs an explicit one:
  # VOL=REF=<an existing dataset> puts it on the same volume, which is what we want anyway
  local volref="${MVS_ALLOC_VOLREF:-$carrier}"
  local jcl; jcl=$(mktemp)
  {
    printf '//%s JOB (ACCT),%s\n' "$job" "'ALLOC'"
    printf '//S1       EXEC PGM=IEFBR14\n'
    printf '//DD1      DD DSN=%s,DISP=(NEW,CATLG,DELETE),\n' "$ds"
    printf '//            VOL=REF=%s,\n' "$volref"
    local sp1="${space%%,*}" sp2="${space##*,}"
    if [ -n "$dir" ]; then
      printf '//            SPACE=(TRK,(%s,%s,%s),RLSE),\n' "$sp1" "$sp2" "$dir"
    else
      printf '//            SPACE=(TRK,(%s,%s),RLSE),\n' "$sp1" "$sp2"
    fi
    printf '//            DCB=(RECFM=%s,LRECL=%s,BLKSIZE=%s)\n' "$recfm" "$lrecl" "$blksize"
  } > "$jcl"

  _vlog "alloc: submitting JCL through $carrier($member)"
  if ! xfer_put "$carrier($member)" "$jcl"; then
    rm -f "$jcl"
    MVS_LAST_ERROR="cannot write the allocation JCL into $carrier"
    return 1
  fi
  rm -f "$jcl"

  mvs_tso "SUBMIT '$carrier($member)'" >/dev/null 2>&1
  local out; out=$(cat "$MVS_OUT")
  mvs_tso "DELETE '$carrier($member)'" >/dev/null 2>&1
  if ! printf '%s\n' "$out" | grep -qi 'SUBMITTED'; then
    MVS_LAST_ERROR="SUBMIT did not accept the allocation JCL"
    printf '%s\n' "$out" >&2
    return 1
  fi

  local i=0
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    if _http_available && _console_log 200 | grep -qE "IEF404I $job|IEF453I $job|IEF452I $job"; then break; fi
    sleep 1
  done
  if _http_available && _console_log 200 | grep -qE "IEF453I $job|IEF452I $job"; then
    MVS_LAST_ERROR="the allocation job failed (JCL error)"
    return 1
  fi

  mvs_tso "LISTDS '$ds'" >/dev/null 2>&1
  local attrs; attrs=$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print}' "$MVS_OUT")
  # a PS dataset that was never written reports DSORG=** - RECFM is the field to trust
  if printf '%s\n' "$attrs" | grep -qE '^ *[A-Z]' && ! printf '%s\n' "$attrs" | grep -qE '^ *\*\*'; then
    _log_add "allocated $ds via JCL ($recfm LRECL=$lrecl BLKSIZE=$blksize)"
    return 0
  fi
  MVS_LAST_ERROR="the allocation job did not create $ds"
  return 1
}

mvs_alloc() { # <ds> [--recfm FB] [--lrecl 80] [--blksize 800] [--dir 10]
              #        [--space "1,1"] [--unit TRACKS] [--ps] [--dry-run]
  local ds="$1"; shift
  local recfm=FB lrecl=80 blksize=800 dir=10 space="1,1" unit=TRACKS dry=0 ps=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --recfm) recfm="$2"; shift ;;
      --lrecl) lrecl="$2"; shift ;;
      --blksize) blksize="$2"; shift ;;
      --dir) dir="$2"; shift ;;
      --space) space="$2"; shift ;;
      --unit) unit="$2"; shift ;;
      --ps) ps=1 ;;
      --dry-run|-n) dry=1 ;;
      *) echo "alloc: unknown option $1" >&2; return 2 ;;
    esac
    shift
  done
  ds=$(printf '%s' "$ds" | tr 'a-z' 'A-Z')
  case "$ds" in *"'"*|"") echo "alloc: invalid dataset name" >&2; return 2 ;; esac
  [ ${#ds} -le 44 ] || { echo "alloc: dataset name longer than 44 characters" >&2; return 2; }

  local full reduced
  if [ "$ps" = 1 ]; then
    full="ALLOCATE DATASET('$ds') NEW CATALOG SPACE($space) $unit DSORG(PS) RECFM($recfm) LRECL($lrecl) BLKSIZE($blksize)"
  else
    full="ALLOCATE DATASET('$ds') NEW CATALOG SPACE($space) $unit DIR($dir) RECFM($recfm) LRECL($lrecl) BLKSIZE($blksize)"
  fi
  if [ "$dry" = 1 ]; then
    printf '%s\n' "$full"
    return 0
  fi

  _alloc_run() { # <command>; sets MVS_ALLOC_OUT, returns 0 when TSO accepted it
    # TSO cannot continue a command across lines: a line that does not fit is simply
    # truncated, so do not even try - the caller falls back to the JCL job.
    if [ ${#1} -gt 78 ]; then
      MVS_ALLOC_OUT="command is ${#1} characters; TSO accepts about 78"
      return 1
    fi
    if [ ${#1} -gt 68 ]; then mvs_tso_long "$1"; else mvs_tso "$1"; fi
    MVS_ALLOC_OUT=$(cat "$MVS_OUT")
    printf '%s\n' "$MVS_ALLOC_OUT" \
      | grep -qE 'IKJ5625[0-9]I|NOT ALLOCATED|DUPLICATE|NOT AUTHORIZED|INVALID|REENTER' && return 1
    return 0
  }

  # A TSO that accepts the command but cannot apply the DCB creates a dataset with **
  # attributes, and IND$FILE then cannot write into it. Check what actually exists.
  _alloc_verify() {
    mvs_tso "LISTDS '$ds'" >/dev/null 2>&1 || return 1
    grep -qiE 'NOT FOUND|NOT CATALOGED' "$MVS_OUT" && return 1
    local attrs; attrs=$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print}' "$MVS_OUT")
    # DSORG may still be ** for a dataset that was never opened; RECFM is what matters
    # (a dataset created without a DCB reports ** for every field)
    printf '%s\n' "$attrs" | grep -qE '^ *[A-Z]' || return 1
    printf '%s\n' "$attrs" | grep -qE '^ *\*\*' && return 1
    return 0
  }

  mvs_login || return $?

  # 1. plain TSO ALLOCATE
  if _alloc_run "$full"; then
    if _alloc_verify; then
      _log_add "allocated $ds ($recfm LRECL=$lrecl BLKSIZE=$blksize DIR=$dir)"
      return 0
    fi
    # the TSO took the command but produced a dataset with no DCB: IND$FILE cannot write
    # into that, so drop it and take the long way round
    mvs_tso "DELETE '$ds'" >/dev/null 2>&1
    _log "alloc: TSO created $ds without DCB attributes (RECFM=**); trying JCL"
  fi

  # 2. reduced keyword set (some TSOs reject RECFM/LRECL but accept SPACE/DIR/BLKSIZE)
  if printf '%s\n' "$MVS_ALLOC_OUT" | grep -q 'INVALID KEYWORD'; then
    if [ "$ps" = 1 ]; then
      reduced="ALLOCATE DATASET('$ds') NEW CATALOG SPACE($space) $unit BLKSIZE($blksize)"
    else
      reduced="ALLOCATE DATASET('$ds') NEW CATALOG SPACE($space) $unit DIR($dir) BLKSIZE($blksize)"
    fi
    _log "alloc: this TSO rejects DCB keywords, retrying without RECFM/LRECL"
    if _alloc_run "$reduced" && _alloc_verify; then
      _log_add "allocated $ds without RECFM/LRECL (TSO rejected those keywords)"
      echo "warning: $ds created, but RECFM/LRECL could not be set on this system" >&2
      return 0
    fi
    mvs_tso "DELETE '$ds'" >/dev/null 2>&1
  fi

  # 3. a JCL job can say everything the command line cannot
  _log "alloc: allocating $ds through a JCL job"
  local dirarg=""; [ "$ps" = 1 ] || dirarg="$dir"
  if _alloc_via_jcl "$ds" "$recfm" "$lrecl" "$blksize" "$space" "$dirarg" "AL$(date +%N | cut -c1-5)"; then
    return 0
  fi

  MVS_LAST_ERROR=$(printf '%s\n' "$MVS_ALLOC_OUT" \
    | grep -E 'IKJ5625[0-9]I|NOT ALLOCATED|DUPLICATE|NOT AUTHORIZED|INVALID' | head -1)
  mvs_diag "alloc $ds failed: ${MVS_LAST_ERROR:-$MVS_LAST_ERROR}"
  printf '%s\n' "$MVS_ALLOC_OUT" >&2
  act Clear; sleep 0.2; act Enter
  _wait_pat "$MVS_READY_PATTERN" 5000 || true
  return 1
}

# ---------------------------------------------------------------- card reader
mvs_submit() { # mvs_submit <jcl-file> - no TSO session needed
  local deck="$1"
  [ -r "$deck" ] || { echo "cannot read $deck" >&2; return 2; }
  { cat "$deck"; printf '/*EOF\n'; } > "/dev/tcp/$MVS_HOST/3505" 2>/dev/null \
    || { echo "card reader on $MVS_HOST:3505 not reachable" >&2; return 4; }
  echo "submitted $(basename "$deck") to $MVS_HOST:3505" >&2
}
