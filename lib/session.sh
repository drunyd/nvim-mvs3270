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
_wait_pat() { # _wait_pat <ere> [timeout_ms]
  local pat="$1" ms="${2:-5000}" i=0 lim=$(( ${2:-5000} / 50 ))
  while [ "$i" -lt "$lim" ]; do
    scrn | grep -qE "$pat" && return 0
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
LOGGED_OFF_PAT='Logon ===>|CREDITS|ENTER USERID|IKJ56700A|Hercules Version' 

# ---------------------------------------------------------------- emulator
session_start() {
  if [ -n "$MVS_ATTACH" ]; then
    _mvs_port=$MVS_ATTACH
    export X3270PORT=$_mvs_port
    _mvs_attached=1
    local i=0
    while [ $i -lt 40 ]; do
      [ -n "$(scrn 2>/dev/null | tr -d ' \n')" ] && { _mvs_started=1; return 0; }
      sleep 0.05; i=$((i + 1))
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
  s3270 -scriptport "$_mvs_port" -model "$MVS_MODEL" "$MVS_HOST" "$MVS_PORT" \
        >"/tmp/mvs3270.$_mvs_port.log" 2>&1 &
  _mvs_pid=$!
  export X3270PORT=$_mvs_port
  local i=0
  while [ $i -lt 80 ]; do
    [ -n "$(scrn 2>/dev/null | tr -d ' \n')" ] && return 0
    sleep 0.05; i=$((i + 1))
  done
  echo "no response from $MVS_HOST:$MVS_PORT" >&2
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
  local ok=0

  act Attn                     # abort a pending IND$FILE, if any
  # LOGOFF is a TSO command: from ISPF it just lands in the Option field as an invalid
  # option, and a closed connection then strands the userid (IKT108I, "IN USE" forever
  # until TSO is restarted). Walk back to a command prompt first.
  if ! scrn | grep -qiE "$MVS_READY_PATTERN"; then
    _leave_ispf 3 || true
  fi
  act Clear; sleep 0.1
  act Enter; sleep 0.2
  scrn | grep -qiE "$MVS_READY_PATTERN" || _leave_ispf 2 || true
  act "String(\"LOGOFF\")"
  act Enter

  # The host log is authoritative and fast when the HTTP console is available; the
  # screen is the fallback (and the only signal in 3270-only setups), so give it more
  # time when there is no log to consult.
  local screen_wait=2000
  _http_available || screen_wait=4000
  sleep 0.3
  if _verify_logoff_log; then ok=1
  elif _wait_pat "$LOGGED_OFF_PAT" "$screen_wait"; then ok=1
  fi

  if [ "$ok" = 0 ]; then
    act Clear; sleep 0.1; act "String(\"LOGOFF\")"; act Enter
    sleep 0.3
    if _verify_logoff_log; then ok=1
    elif _wait_pat "$LOGGED_OFF_PAT" "$screen_wait"; then ok=1
    fi
  fi

  _mvs_logged_on=0
  if [ "$ok" = 1 ]; then
    _vlog "logoff confirmed"
  elif _http_available; then
    echo "WARNING: $MVS_USER may still be logged on - check for a stranded session" >&2
  else
    echo "WARNING: logoff could not be verified (no HTTP console); if the userid is now IN USE, clear TSO with 'P TSO' + 'S TSO'" >&2
  fi
  return 0
}

# ---------------------------------------------------------------- TSO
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

# NOTE: never run mvs_tso inside $(...) -- the session must live in the main shell,
# otherwise the logon happens in a subshell and the parent's cleanup cannot log off.
MVS_OUT=""
mvs_tso() { # mvs_tso <command>; paged output lands in $MVS_OUT
  mvs_login || return $?
  mvs_ready
  act "String(\"$1\")"
  act Enter
  _unlock || _wait_pat "\*\*\*|READY|INVALID|NOT |IKJ" 20000 || true
  _wait_pat "\*\*\*|READY|INVALID|NOT |IKJ" 20000 || true
  MVS_OUT=$(mktemp)
  local pages
  pages=$(_page_loop "$MVS_OUT")
  grep -vF "$1" "$MVS_OUT" > "$MVS_OUT.f" 2>/dev/null && mv "$MVS_OUT.f" "$MVS_OUT"
  _vlog "tso: $pages page(s)"
  return 0
}

# Run a TSO command and fail if the host printed an error for it.
mvs_tso_ok() {
  mvs_tso "$1" || return 1
  if grep -qiE "ALREADY EXISTS|NOT FOUND|INVALID|COMMAND NOT|NOT AUTHORIZED|FAILED|IKJ5[0-9]+I .*(ERROR|NOT)" "$MVS_OUT" 2>/dev/null; then
    MVS_LAST_ERROR=$(grep -iE "ALREADY EXISTS|NOT FOUND|INVALID|NOT AUTHORIZED|FAILED" "$MVS_OUT" | head -1)
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------- transfers
xfer_get() { # xfer_get <DS(MEM)> <localfile>
  local host="$1" local="$2"
  mvs_ready
  rm -f "$local"    # IND$FILE defaults to Exist=keep; an existing (mktemp) file fails
  act "Transfer(Direction=receive,\"HostFile='$host'\",LocalFile=$local,Mode=ascii,Cr=remove,Exist=replace)"
}

xfer_put() { # xfer_put <DS(MEM)> <localfile> [extra options]
  local host="$1" local="$2" extra="${3:-}"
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
_recover_answers() {
  local i=0 out id kind
  while [ "$i" -lt 10 ]; do
    i=$((i + 1))
    out=$(_con '/D R')                 # operator display: outstanding replies
    id=$(_reply_id "$out")
    [ -z "$id" ] && return 0
    kind=$(_reply_kind "$out")
    case "$kind" in
      IKT012D) _vlog "reply $id: U (termination)"; _con "/R $id,U" >/dev/null ;;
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

mvs_recover() { # stop and restart the TSO/TCAS started task (ends stranded sessions)
  local out
  _con '/P TSO' >/dev/null || return $?
  sleep 1
  # P TSO asks how to proceed (SIC = end the sessions now); answer everything it asks.
  _recover_answers || { echo "TSO did not accept a reply - check the console at http://$MVS_HOST:$MVS_HTTP/" >&2; return 1; }
  # the address space has to be gone before starting it again, otherwise the old sessions
  # simply reconnect to the new TCAS (that is how "0002 USERS ACTIVE" survived a restart)
  local i=0
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    _tso_active || break
    _recover_answers >/dev/null 2>&1 || true
    sleep 1
  done
  if _tso_active; then
    echo "TSO did not stop (still active after 20s) - see the console at http://$MVS_HOST:$MVS_HTTP/" >&2
    return 1
  fi
  _con '/S TSO' >/dev/null
  sleep 2
  _recover_answers >/dev/null 2>&1 || true
  if _wait_tso_up 20; then
    echo "TSO restarted - logon should work now"
    return 0
  fi
  echo "TSO did not come back - check the console at http://$MVS_HOST:$MVS_HTTP/" >&2
  return 1
}

# ---------------------------------------------------------------- dataset allocation
# `put`/`sync` only write into datasets that exist. A new PDS has to be catalogued first,
# and the only path that works with RAKF here is a TSO ALLOCATE (JCL IEFBR14 jobs are
# rejected - see m0/NOTES.md).
#
#   ALLOCATE DATASET('X') NEW CATALOG SPACE(1,1) TRACKS DSORG(PO) RECFM(FB) LRECL(80)
#            BLKSIZE(800) DIR(10)
mvs_alloc() { # <ds> [--recfm FB] [--lrecl 80] [--blksize 800] [--dir 10]
              #        [--space "1,1"] [--unit TRACKS] [--dry-run]
  local ds="$1"; shift
  local recfm=FB lrecl=80 blksize=800 dir=10 space="1,1" unit=TRACKS dry=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --recfm) recfm="$2"; shift ;;
      --lrecl) lrecl="$2"; shift ;;
      --blksize) blksize="$2"; shift ;;
      --dir) dir="$2"; shift ;;
      --space) space="$2"; shift ;;
      --unit) unit="$2"; shift ;;
      --dry-run|-n) dry=1 ;;
      *) echo "alloc: unknown option $1" >&2; return 2 ;;
    esac
    shift
  done
  ds=$(printf '%s' "$ds" | tr 'a-z' 'A-Z')
  case "$ds" in
    *"'"*|"") echo "alloc: invalid dataset name" >&2; return 2 ;;
  esac
  [ ${#ds} -le 44 ] || { echo "alloc: dataset name longer than 44 characters" >&2; return 2; }

  local cmd="ALLOCATE DATASET('$ds') NEW CATALOG SPACE($space) $unit DSORG(PO) RECFM($recfm) LRECL($lrecl) BLKSIZE($blksize) DIR($dir)"
  if [ "$dry" = 1 ]; then
    printf '%s\n' "$cmd"
    return 0
  fi
  mvs_login || return $?
  mvs_tso "$cmd" || return $?
  local out; out=$(cat "$MVS_OUT")
  if printf '%s\n' "$out" | grep -qE 'IKJ5625[0-9]I|NOT ALLOCATED|DUPLICATE|NOT AUTHORIZED|INVALID'; then
    MVS_LAST_ERROR=$(printf '%s\n' "$out" | grep -E 'IKJ5625[0-9]I|NOT ALLOCATED|DUPLICATE|NOT AUTHORIZED|INVALID' | head -1)
    mvs_diag "alloc $ds failed: $MVS_LAST_ERROR"
    printf '%s\n' "$out" >&2
    return 1
  fi
  _log_add "allocated $ds ($recfm LRECL=$lrecl BLKSIZE=$blksize DIR=$dir)"
  return 0
}

# ---------------------------------------------------------------- card reader
mvs_submit() { # mvs_submit <jcl-file> - no TSO session needed
  local deck="$1"
  [ -r "$deck" ] || { echo "cannot read $deck" >&2; return 2; }
  { cat "$deck"; printf '/*EOF\n'; } > "/dev/tcp/$MVS_HOST/3505" 2>/dev/null \
    || { echo "card reader on $MVS_HOST:3505 not reachable" >&2; return 4; }
  echo "submitted $(basename "$deck") to $MVS_HOST:3505" >&2
}
