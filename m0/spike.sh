#!/usr/bin/env bash
# M0 spike: prove the IND$FILE + screen-scrape pipeline against a real TK4- host.
# Uses s3270's script port, exactly the way the Neovim plugin's scriptport backend will.
#
#   MVS_PASS=... ./spike.sh login     # just get to TSO READY
#   MVS_PASS=... ./spike.sh list      # LISTC / LISTDS, dumped to screens/
#   MVS_PASS=... ./spike.sh roundtrip # download -> edit -> upload -> download -> cmp
#   MVS_PASS=... ./spike.sh cleanup   # delete the temp member
#   MVS_PASS=... ./spike.sh all
set -uo pipefail

HOST=${MVS_HOST:-192.168.1.142}
PORT=${MVS_PORT:-3270}
SP=${SP:-4000}
USER=${MVS_USER:-HERC01}
PASS=${MVS_PASS:?set MVS_PASS}
HERE=$(cd "$(dirname "$0")" && pwd)
SCR=$HERE/screens
FILES=$HERE/files
mkdir -p "$SCR" "$FILES"

export X3270PORT=$SP
s3270_pid=""

log() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

act() { # run an action, show the emulator's error text when it fails
  local out
  if ! out=$(x3270if "$1" 2>&1); then
    echo "action failed: $1"
    [ -n "$out" ] && echo "   -> $out"
    return 1
  fi
  return 0
}

scrn() { x3270if ascii 2>/dev/null; }

dump() { scrn | tee "$SCR/$1.txt" >/dev/null; echo "  screen -> $SCR/$1.txt"; }

waitfor() { # waitfor <grep-pattern> [seconds]
  local pat="$1" t="${2:-15}" i=0
  while [ "$i" -lt $((t * 2)) ]; do
    if scrn | grep -qiE "$pat"; then return 0; fi
    sleep 0.5; i=$((i + 1))
  done
  echo "  TIMEOUT waiting for /$pat/"
  return 1
}

start_emulator() {
  s3270 -scriptport "$SP" "$HOST" "$PORT" &
  s3270_pid=$!
  sleep 2
  waitfor "." 15 || true
}

stop_emulator() {
  act Quit
  [ -n "$s3270_pid" ] && wait "$s3270_pid" 2>/dev/null
}

login() {
  log "connecting to $HOST:$PORT"
  waitfor "Hercules Version|Logon|USERID" 20 || true
  dump 01-connected

  # first connection shows the Hercules logo; CLEAR gets to the logon panel
  act Clear; sleep 1
  dump 02-logon-panel

  log "sending userid"
  act "String($USER)"; act Enter; sleep 2
  dump 03-after-userid

  if scrn | grep -qi "PASSWORD"; then
    log "sending password"
    act "String($PASS)"; act Enter; sleep 3
    dump 04-after-password
  fi

  # Welcome banner / fortune cookie: ENTER through them. The TSO Applications panel
  # pre-fills "Option ===> 1", so never press ENTER once its title is on screen.
  local i=0
  while [ "$i" -lt 8 ]; do
    scrn | grep -q "TSO Applications" && break
    act Enter; sleep 2; i=$((i + 1))
  done
  if scrn | grep -q "TSO Applications"; then
    log "on the TSO Applications menu"
  else
    log "DID NOT REACH the TSO Applications menu"; dump 05-menu-missed; return 1
  fi
  dump 05-tso-applications

  log "PF(3) -> READY"
  act 'PF(3)'; sleep 2
  if ! scrn | grep -qi "READY"; then
    act 'PF(3)'; sleep 2   # an application may have been active
  fi
  dump 06-ready
  if scrn | grep -qi "READY"; then log "at TSO READY"; else log "NOT at READY"; return 1; fi
}

# Always end the TSO session: quitting s3270 without LOGOFF leaves the userid
# stuck in "WAITING FOR RECONNECT ... IN USE" (see NOTES.md).
logoff() {
  # NEVER gate this on "READY": a paged listing (LISTDS ... MEMBERS ends with "***")
  # leaves the screen without a READY prompt, and the old guard silently skipped the
  # logoff -- which is exactly how HERC01/HERC02 got stranded.
  log "LOGOFF"
  # get out of any full-screen application first
  if scrn | grep -qiE "REVIEW FRONT END|RFE ENDED|Command ===>"; then
    act 'PF(3)'; sleep 1; act 'PF(3)'; sleep 1
  fi
  # a timed-out IND$FILE leaves the session mid-transfer: PA1 aborts it
  act Attn; sleep 1
  act Clear; sleep 1.5        # also cancels a paged listing
  act Home; act EraseEOF
  act 'String("LOGOFF")'
  act Enter
  sleep 3
  dump 99-logoff
  if scrn | grep -qiE "ENTER USERID|IKJ56700A|Hercules Version"; then
    log "logged off cleanly"
    return 0
  fi
  # one more try: Clear, then LOGOFF again
  act Clear; sleep 1.5; act Home; act EraseEOF
  act 'String("LOGOFF")'; act Enter; sleep 3
  dump 99-logoff-retry
  if scrn | grep -qiE "ENTER USERID|IKJ56700A|Hercules Version"; then
    log "logged off cleanly (retry)"
    return 0
  fi
  log "WARNING: logoff not confirmed on screen -- checking the host log"
  local host="${HERC_HOST:-192.168.1.142}" port="${HERC_HTTP:-8038}"
  if curl -s --max-time 8 "http://$host:$port/cgi-bin/tasks/syslog" | tr -d '\000' \
       | grep -aqe "IEF126I $USER" ; then
    log "host log confirms LOGGED OFF (screen check was just too early)"
    return 0
  fi
  log "WARNING: $USER still logged on -- a session may be stranded"
  return 1
}

ready() {   # force a freshly painted READY prompt (with a formatted input field)
  # Clear gives a blank screen; Enter makes TSO repaint READY *with a field*.
  # Do NOT Home()/EraseEOF() after this: Home moves into a short field and
  # Transfer() then fails with "input field too small".
  act Clear; sleep 1.2
  act Enter; sleep 1.8
}

tso() { # tso <command> <screen-name>
  # A TSO READY screen is one big unprotected field that still holds the previous
  # panel text, so typing without clearing produces "INVALID KEYWORD, ALL****...".
  # Clear() resets the host screen, then Home+EraseEOF guarantees a blank line.
  ready
  act "String(\"$1\")"      # double quotes: action params with spaces/parens/quotes
  act Enter
  sleep 1.5
  waitfor "READY|INVALID|IKJ|NOT " 20 || true
  dump "$2"
}

# --- paging ------------------------------------------------------------------
# TSO writes one screenful, then a "***" continuation marker on the last line and
# unlocks the keyboard (no READY prompt). Each Enter() delivers the next page; the
# final page ends with READY and no marker.
page_loop() { # page_loop <name>  -> screens/<name>.full.txt, echoes the page count
  local name=$1 page=0 out marker
  : > "$SCR/$name.full.txt"
  while [ "$page" -lt 60 ]; do
    page=$((page + 1))
    out=$(scrn | sed -e 's/[[:space:]]*$//')
    marker=$(printf '%s\n' "$out" | grep -cE '^ *\*\*\* *$')
    printf '%s\n' "$out" \
      | grep -vE '^ *$|^ *READY *$|^ *\*\*\* *$|^LISTC |^LISTDS ' \
      >> "$SCR/$name.full.txt"
    dump "$name.page$page" >/dev/null
    if [ "$marker" -eq 0 ]; then break; fi
    act Enter
    sleep "${PAGE_DELAY:-2.5}"
  done
  echo "$page"
}

tso_paged() { # tso_paged <command> <name>
  ready
  act "String(\"$1\")"
  act Enter
  sleep 2.5
  local pages
  pages=$(page_loop "$2")
  log "$2: $pages page(s), $(wc -l < "$SCR/$2.full.txt") lines captured"
}

list() {
  # NB: ENT('HERC01') matches the *alias* HERC01 in SYS1.VMASTCAT and stops there.
  # LEVEL() lists everything under the prefix.
  # Compact form (no ALL): one "NONVSAM ------- NAME" line + an IN-CAT line per
  # dataset -- ~2 lines each instead of 9, so far fewer pages to scrape.
  log "LISTC LEVEL('$USER')"
  tso_paged "LISTC LEVEL('$USER')" 10-listc
  echo "--- datasets found: $(grep -cE '^ *(NONVSAM|ALIAS|GDG|CLUSTER|PATH)' "$SCR/10-listc.full.txt") ---"
  grep -oE '(NONVSAM|ALIAS|GDG|CLUSTER|PATH) -+ +[^ ]+' "$SCR/10-listc.full.txt" | sed 's/  */ /g' | head -8

  log "LISTC ENT('$USER.PRACTICE.JCL') ALL"
  tso_paged "LISTC ENT('$USER.PRACTICE.JCL') ALL" 10b-listc-one

  log "LISTDS '$USER.PRACTICE.JCL'   (attributes only)"
  tso_paged "LISTDS '$USER.PRACTICE.JCL'" 10c-listds-attrs
  grep -A3 -- '--RECFM' "$SCR/10c-listds-attrs.full.txt" | head -5

  log "LISTDS 'SYS2.JCLLIB' MEMBERS"
  tso_paged "LISTDS 'SYS2.JCLLIB' MEMBERS" 11-listds-sys2-jcllib
  echo "--- volume line: $(grep -m1 -E '^ *[A-Z0-9]{6} *$' "$SCR/11-listds-sys2-jcllib.full.txt") ---"
  echo "--- members counted: $(grep -cE '^ *[A-Z$#@][A-Z0-9$#@]{0,7} *$' "$SCR/11-listds-sys2-jcllib.full.txt") ---"
  grep -E '^ *[A-Z]' "$SCR/11-listds-sys2-jcllib.full.txt" | sed -n '1,5p;$p'
  grep -q '\*\*\*' "$SCR/11-listds-sys2-jcllib.full.txt" && echo "--- WARNING: marker left in output ---"
}

roundtrip() {
  local ds="${RT_DS:-HERC01.PRACTICE.JCL}" mem="${RT_MEM:-HELLO}" tmp="${RT_TMP:-M0TMP}"
  rm -f "$FILES/hello.orig" "$FILES/hello.back" "$FILES/hello.edited"

  log "download $ds($mem)"
  ready
  act "Transfer(Direction=receive,\"HostFile='$ds($mem)'\",LocalFile=$FILES/hello.orig,Mode=ascii,Cr=remove)"
  sleep 1
  [ -s "$FILES/hello.orig" ] && { echo "  got $(wc -c <"$FILES/hello.orig") bytes"; head -3 "$FILES/hello.orig"; } || echo "  DOWNLOAD FAILED"
  dump 20-after-download

  log "columns 73-80 in the download"
  awk '{ printf "  len=%2d  seq=[%s]\n", length($0), substr($0,73,8) }' "$FILES/hello.orig"

  # local edit: add one comment line after the JOB card
  awk 'NR==2 && !done { print "//* M0 ROUNDTRIP TEST"; done=1 } { print }' "$FILES/hello.orig" > "$FILES/hello.edited"

  log "upload to $ds($tmp)"
  ready
  act "Transfer(Direction=send,\"HostFile='$ds($tmp)'\",LocalFile=$FILES/hello.edited,Mode=ascii,Cr=remove,Exist=replace,Recfm=fixed,Lrecl=80,Blksize=3120)"
  sleep 1
  dump 21-after-upload

  log "download it back"
  ready
  act "Transfer(Direction=receive,\"HostFile='$ds($tmp)'\",LocalFile=$FILES/hello.back,Mode=ascii,Cr=remove)"
  sleep 1
  dump 22-after-download-back

  if [ -s "$FILES/hello.back" ]; then
    if cmp -s "$FILES/hello.edited" "$FILES/hello.back"; then
      log "ROUND TRIP BYTE-IDENTICAL"
    else
      log "ROUND TRIP DIFFERS"
      diff -u "$FILES/hello.edited" "$FILES/hello.back" | head -20
    fi
  else
    log "round-trip download FAILED"
  fi
}

cleanup() {
  local ds="${RT_DS:-HERC01.PRACTICE.JCL}" tmp="${RT_TMP:-M0TMP}"
  log "delete $ds($tmp)"
  tso "DELETE '$ds($tmp)'" 30-delete-tmp
  scrn | grep -iE "READY|DELETED|NOT FOUND|IKJ" | head -5
}

# log off first, then close the emulator; Quit may legitimately fail once the
# host has dropped the session, so it is best-effort.
finish() {
  logoff
  x3270if Quit >/dev/null 2>&1 || true
  [ -n "$s3270_pid" ] && timeout 5 tail --pid="$s3270_pid" -f /dev/null 2>/dev/null
  [ -n "$s3270_pid" ] && kill "$s3270_pid" 2>/dev/null
  return 0
}

trap finish EXIT INT TERM

case "${1:-all}" in
  login) start_emulator; login ;;
  list) start_emulator; login && list ;;
  roundtrip) start_emulator; login && roundtrip ;;
  cleanup) start_emulator; login && cleanup ;;
  all) start_emulator; login && { list; roundtrip; cleanup; } ;;
  *) echo "usage: $0 login|list|roundtrip|cleanup|all"; exit 2 ;;
esac
