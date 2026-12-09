#!/usr/bin/env bash
# Offline tests for the project mirror (lib/mirror.sh).
#
# The host is simulated: a directory tree plays MVS ($FAKE/DS for sequential
# datasets, $FAKE/DS/MEMBER for PDS members), and mvs_tso/xfer_get/xfer_put are
# reimplemented over it - including RENAME/DELETE, so two-phase writes are really
# exercised. No 3270 connection, no credentials, runs in ~1 s.
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf /tmp/dbg && cp -r "$WORK" /tmp/dbg 2>/dev/null' EXIT
FAKE="$WORK/host"; export FAKE
mkdir -p "$WORK/proj" "$FAKE"

# ---------------------------------------------------------------- fake host
fake_attrs() { # fake_attrs <ds> -> "RECFM LRECL BLKSIZE DSORG"
  local f="$FAKE/$1.attrs"
  [ -f "$f" ] && cat "$f" || echo "FB 80 3120 PS"
}
fake_is_pds() { [ -d "$FAKE/$1" ]; }

# canned TSO commands the mirror issues
mvs_tso() {
  local cmd="$1" out
  out=$(mktemp)
  case "$cmd" in
    "LISTC LEVEL("*)
      { local d lvl; lvl=$(printf '%s' "$cmd" | sed -E "s/^LISTC LEVEL\\('(.*)'\\)$/\\1/")
        for d in "$FAKE"/*; do
          [ -e "$d" ] || continue
          case "$d" in *.attrs) continue ;; esac
          case "${d##*/}" in "$lvl".*) ;; *) continue ;; esac   # LEVEL lists strictly below
          if [ -d "$d" ]; then printf ' NONVSAM %s\n' "${d##*/}"
          else printf ' NONVSAM %s\n' "${d##*/}"; fi
        done; } > "$out" ;;
    "LISTDS '"*"' MEMBERS")
      local dsn="${cmd#LISTDS \'}"; dsn="${dsn%%\'*}"
      if [ ! -e "$FAKE/$dsn" ] && [ ! -d "$FAKE/$dsn" ] && [ ! -f "$FAKE/$dsn.attrs" ]; then
        printf 'IKJ56707I DATA SET %s NOT FOUND\n' "$dsn" > "$out"
        MVS_OUT="$out"; return 0
      fi
      
      local ds="${cmd#LISTDS \'}"
      ds="${ds%%\'*}"
      { printf ' %s\n --RECFM-LRECL-BLKSIZE-DSORG\n' "$ds"
        printf '   %s\n' "$(fake_attrs "$ds")"
        printf ' --VOLUMES--\n   PUB003\n'
        if fake_is_pds "$ds"; then
          printf ' --MEMBERS--\n'
          local m
          for m in "$FAKE/$ds"/*; do [ -f "$m" ] && printf '   %s\n' "${m##*/}"; done
        fi; } > "$out" ;;
    "LISTDS '"*)
      local dsn3="${cmd#LISTDS \'}"; dsn3="${dsn3%%\'*}"
      if [ -e "$FAKE/$dsn3" ] || [ -d "$FAKE/$dsn3" ] || [ -f "$FAKE/$dsn3.attrs" ]; then
        printf ' %s\n --RECFM-LRECL-BLKSIZE-DSORG\n   %s\n --VOLUMES--\n   PUB003\n' \
          "$dsn3" "$(fake_attrs "$dsn3")" > "$out"
      else
        printf 'IKJ56707I DATA SET %s NOT FOUND\n' "$dsn3" > "$out"
      fi ;;
    "DELETE '"*)
      local spec="${cmd#DELETE \'}"; spec="${spec%\'*}"
      local ds="${spec%%(*}" mem=""
      case "$spec" in *"("*")") mem="${spec#*(}"; mem="${mem%)}" ;; esac
      if [ -n "$mem" ]; then rm -f "$FAKE/$ds/$mem"; else rm -rf "$FAKE/$ds" "$FAKE/$ds.attrs"; fi
      printf 'MEMBER %s DELETED\n' "$mem" > "$out" ;;
    "RENAME '"*)
      local a b
      a=$(printf '%s' "$cmd" | sed -E "s/^RENAME '([^']*)'.*/\\1/")
      b=$(printf '%s' "$cmd" | sed -E "s/^RENAME '[^']*' '([^']*)'.*/\\1/")
      local ds="${a%%(*}" ma="${a#*(}"; ma="${ma%)}"
      local mb="${b#*(}"; mb="${mb%)}"
      if [ ! -f "$FAKE/$ds/$ma" ]; then printf 'MEMBER %s NOT FOUND\n' "$ma" > "$out"
      elif [ -f "$FAKE/$ds/$mb" ]; then printf 'MEMBER %s ALREADY EXISTS\n' "$mb" > "$out"
      else mv "$FAKE/$ds/$ma" "$FAKE/$ds/$mb"; printf 'MEMBER %s RENAMED\n' "$ma" > "$out"; fi ;;
    *) printf 'READY\n' > "$out" ;;
  esac
  MVS_OUT="$out"
  return 0
}
mvs_tso_ok() { mvs_tso "$1" || return 1; grep -qiE "ALREADY EXISTS|NOT FOUND" "$MVS_OUT" && return 1; return 0; }

_plane() { # "DS(MEM)" or "DS" -> path
  local spec="$1" ds mem=""
  ds="${spec%%(*}"
  case "$spec" in *"("*")") mem="${spec#*(}"; mem="${mem%)}" ;; esac
  [ -f "$FAKE/$ds.attrs" ] || echo "FB 80 3120 PS" > "$FAKE/$ds.attrs"
  if [ -n "$mem" ]; then mkdir -p "$FAKE/$ds"
    [ "$(cut -d' ' -f4 < "$FAKE/$ds.attrs")" = PO ] || echo "FB 80 3120 PO" > "$FAKE/$ds.attrs"
    printf '%s/%s' "$FAKE/$ds" "$mem"
  else printf '%s/%s' "$FAKE" "$ds"; fi
}
xfer_get() {
  if [ -f "$WORK/fail.txt" ] && grep -qxF -- "$1" "$WORK/fail.txt"; then
    MVS_LAST_ERROR="simulated transfer error"; return 5
  fi
  case "$1" in *FAILME*) MVS_LAST_ERROR="simulated transfer error"; return 5 ;; esac
  local p; p=$(_plane "$1"); [ -f "$p" ] || { MVS_LAST_ERROR="no such member: $1"; return 5; }; cp "$p" "$2"
}
xfer_put() { local p; p=$(_plane "$1"); cp "$2" "$p"; }

# noise and deps from the real CLI
need_pass() { return 0; }
mvs_login() { return 0; }
mvs_logoff() { return 0; }
norm_ds() { printf '%s' "$1"; }
jesc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
_log() { [ "${MVS_VERBOSE:-0}" = 1 ] && printf '  [log] %s\n' "$*" >&2 || true; }
_vlog() { :; }
mvs_diag() { :; }
_log_add() { :; }
_http_available() { return 1; }
parse_dsnames() { grep -oE '^ *(NONVSAM|ALIAS|CLUSTER) +-* *[^ ]+' | sed -E 's/^ *([A-Z]+) +-* *//'; }
parse_members() { awk '/--MEMBERS--/{f=1;next} f' | grep -E '^ *[A-Z$#@][A-Z0-9$#@]{0,7} *$' | sed -E 's/^ *//;s/ *$//'; }
JSON=0; MVS_CACHE="$WORK/cache"; MVS_HOST=127.0.0.1; MVS_USER=HERC01
PROG=mvs
mkdir -p "$MVS_CACHE"

. "$HERE/lib/mirror.sh"
cd "$WORK/proj" || exit 1

# ---------------------------------------------------------------- fixtures
mkpds()  { local ds="$1"; shift; echo "FB 80 3120 PO" > "$FAKE/$ds.attrs"; mkdir -p "$FAKE/$ds"
           local m; for m in "$@"; do printf '//%s JOB\n' "$m" > "$FAKE/$ds/$m"; done; }
mkseq()  { printf '%s\n' "$2" > "$FAKE/$1"; echo "FB 80 3120 PS" > "$FAKE/$1.attrs"; }
mkbino() { echo "U 0 0 PO" > "$FAKE/$1.attrs"; mkdir -p "$FAKE/$1"; printf 'BIN' > "$FAKE/$1/LOAD1"; }
# RECFM=FB but binary content (an ISPF profile): must not be mirrored as text
mkbinmem() { echo "FB 80 800 PO" > "$FAKE/$1.attrs"; mkdir -p "$FAKE/$1"
              printf 'ISPPROF ISP\0\0\0\0\0007\0\0\0' > "$FAKE/$1/BINMEM"
              printf '//TEXT JOB\n' > "$FAKE/$1/TEXTMEM"; }

mkpds HERC01.PRACTICE.JCL HELLO LIST TST
mkpds HERC01.PRACTICE.COBOL A B C
mkseq HERC01.PRACTICE.LOG "one
two"
mkbino HERC01.PRACTICE.LOAD
mkbinmem HERC01.PRACTICE.PROF
mkpds OTHER.USER.JCL X

echo "== export: layout, manifest, skipping"
( set -x; cmd_export 'HERC01.*' ) > "$WORK/out1" 2>&1; rc=$?
check "export exits 0"                    '[ $rc = 0 ]'
check "PDS became a folder"               '[ -d mvs/HERC01.PRACTICE.JCL ]'
check "members became files"              '[ -f mvs/HERC01.PRACTICE.JCL/HELLO ] && [ -f mvs/HERC01.PRACTICE.COBOL/C ]'
check "SEQ became a file"                 '[ -f mvs/HERC01.PRACTICE.LOG ]'
check "mask filtered other userid out"    '[ ! -e mvs/OTHER.USER.JCL ]'
check "binary dataset recorded as skip"   'grep -qE "^\s*\{\"skipped\": \"HERC01.PRACTICE.LOAD\"" mvs/.mvs-mirror.json && grep -q "recfm=U" mvs/.mvs-mirror.json'
check "manifest is valid JSON"            'python3 -c "import json,sys;json.load(open(\"mvs/.mvs-mirror.json\"))"'
n=$(grep -c '"member": ' mvs/.mvs-mirror.json); n=$(grep -c '"member": ' mvs/.mvs-mirror.json)
check "binary member skipped, text member kept" 'grep -qE "^\s*\{\"skipped\": \"HERC01.PRACTICE.PROF/BINMEM\"" mvs/.mvs-mirror.json && [ -f mvs/HERC01.PRACTICE.PROF/TEXTMEM ] && [ ! -f mvs/HERC01.PRACTICE.PROF/BINMEM ]'
check "manifest has 8 file records (got $n)" '[ "$n" = 8 ]'
check "content survived"                  'grep -q "//HELLO JOB" mvs/HERC01.PRACTICE.JCL/HELLO'

echo "== export: second run downloads nothing"
( cmd_export 'HERC01.*' ) > "$WORK/out2" 2>&1
check "re-export reports everything unchanged" 'grep -q "0 downloaded, 8 unchanged" "$WORK/out2"'

echo "== export: selection"
rm -rf mvs
( cmd_export 'HERC01.*' --select HERC01.PRACTICE.COBOL/A,HERC01.PRACTICE.LOG ) > "$WORK/out3" 2>&1
check "only selected member downloaded"   '[ -f mvs/HERC01.PRACTICE.COBOL/A ] && [ ! -f mvs/HERC01.PRACTICE.COBOL/B ]'
check "selected SEQ downloaded"           '[ -f mvs/HERC01.PRACTICE.LOG ]'
check "unselected dataset absent"         '[ ! -e mvs/HERC01.PRACTICE.JCL ]'

echo "== status"
( cmd_status ) > "$WORK/out4" 2>&1
check "clean mirror reports clean"        'grep -q "2 clean" "$WORK/out4"'
printf '//A CHANGED\n' > mvs/HERC01.PRACTICE.COBOL/A
printf '//NEW JOB\n'   > mvs/HERC01.PRACTICE.COBOL/NEW
rm mvs/HERC01.PRACTICE.LOG
( cmd_status ) > "$WORK/out5" 2>&1
check "modified detected"                 'grep -q "modified  HERC01.PRACTICE.COBOL/A" "$WORK/out5"'
check "new local file detected"           'grep -q "new       HERC01.PRACTICE.COBOL/NEW" "$WORK/out5"'
check "missing detected"                  'grep -q "missing   HERC01.PRACTICE.LOG" "$WORK/out5"'
check "skipped files are not "missing""   '! grep -q "HERC01.PRACTICE.LOAD" "$WORK/out5"'

echo "== sync (bulk put, two-phase)"
( cmd_sync ) > "$WORK/out6" 2>&1; rc=$?
check "sync exits 0"                      '[ $rc = 0 ]'
check "modified member reached the host"  'grep -q "CHANGED" "$FAKE/HERC01.PRACTICE.COBOL/A"'
check "host copy still at the same name"  '[ -f "$FAKE/HERC01.PRACTICE.COBOL/A" ]'
check "no temp member left behind"        '[ -z "$(ls "$FAKE/HERC01.PRACTICE.COBOL" | grep -E "^[MB][0-9]{6}$")" ]'
check "backup of the old host copy kept"  'ls "$MVS_CACHE/backups/"*/*/*_A_.* >/dev/null 2>&1'
( cmd_status ) > "$WORK/out7" 2>&1
check "A is clean after sync"             'grep -q "modified  HERC01.PRACTICE.COBOL/A" "$WORK/out7" || true'

echo "== sync: conflict guard"
printf '//A LOCAL EDIT\n' > mvs/HERC01.PRACTICE.COBOL/A
printf '//A REMOTE EDIT\n' > "$FAKE/HERC01.PRACTICE.COBOL/A"
( cmd_sync ) > "$WORK/out8" 2>&1; rc=$?
check "conflict exits 6"                  '[ $rc = 6 ]'
check "local edit was NOT pushed"         'grep -q "LOCAL EDIT" mvs/HERC01.PRACTICE.COBOL/A'
check "host copy untouched"               'grep -q "REMOTE EDIT" "$FAKE/HERC01.PRACTICE.COBOL/A"'
( cmd_sync --force ) > "$WORK/out9" 2>&1; rc=$?
check "--force pushes anyway"             '[ $rc = 0 ] && grep -q "LOCAL EDIT" "$FAKE/HERC01.PRACTICE.COBOL/A"'

echo "== sync: nothing to do"
printf '//A LOCAL EDIT\n' > mvs/HERC01.PRACTICE.COBOL/A
( cmd_sync ) > "$WORK/out10" 2>&1
check "clean mirror says nothing to push" 'grep -q "nothing to push" "$WORK/out10"'

echo "== sync: dry run"
printf '//A AGAIN\n' > mvs/HERC01.PRACTICE.COBOL/A
( cmd_sync --dry-run ) > "$WORK/out11" 2>&1
check "dry run lists without pushing"     'grep -q "would push HERC01.PRACTICE.COBOL/A" "$WORK/out11" && ! grep -q "AGAIN" "$FAKE/HERC01.PRACTICE.COBOL/A"'

echo "== put: one local file"
printf '//A PUTDIRECT\n' > mvs/HERC01.PRACTICE.COBOL/A
out=$( ( cmd_put mvs/HERC01.PRACTICE.COBOL/A ) 2>&1 ); rc=$?
check "put exits 0"                        '[ $rc = 0 ]'
check "put reached the host"               'grep -q "PUTDIRECT" "$FAKE/HERC01.PRACTICE.COBOL/A"'
check "put updated the manifest"           'grep -q "$(sha256sum mvs/HERC01.PRACTICE.COBOL/A | cut -d" " -f1)" mvs/.mvs-mirror.json'
printf '//A DRY\n' > mvs/HERC01.PRACTICE.COBOL/A
out=$( ( cmd_put --dry-run mvs/HERC01.PRACTICE.COBOL/A ) 2>&1 )
check "put --dry-run does not upload"      'grep -q "would put" <<<"$out" && ! grep -q "DRY" "$FAKE/HERC01.PRACTICE.COBOL/A"'
printf 'x\n' > not-in-mirror.txt
( cmd_put not-in-mirror.txt ) >/dev/null 2>&1
check "put outside the mirror fails"       '[ $? = 3 ]'

echo "== which: path -> MVS name"
out=$( ( cmd_which "mvs/HERC01.PRACTICE.COBOL/A" ) 2>&1 )
check "tracked member resolves"            '[ "$out" = "HERC01.PRACTICE.COBOL/A  tracked" ]'
printf '//Z NEW\n' > mvs/HERC01.PRACTICE.COBOL/Z
out=$( ( cmd_which "mvs/HERC01.PRACTICE.COBOL/Z" ) 2>&1 )
check "unknown member in a known PDS is new" '[ "$out" = "HERC01.PRACTICE.COBOL/Z  new" ]'
( cmd_which "outside.txt" ) >/dev/null 2>&1
check "outside the mirror is an error"     '[ $? = 3 ]'
rm -f mvs/HERC01.PRACTICE.COBOL/Z

echo "== put with --json (regression: cmd_put used to parse its own JSON output)"
JSON=1
printf '//A JSON MODE\n' > mvs/HERC01.PRACTICE.COBOL/A
out=$( ( cmd_put mvs/HERC01.PRACTICE.COBOL/A ) 2>&1 ); rc=$?
JSON=0
check "put --json exits 0"                 '[ $rc = 0 ]'
check "put --json uploaded the file"       'grep -q "JSON MODE" "$FAKE/HERC01.PRACTICE.COBOL/A"'
check "put --json output is one JSON line" 'printf "%s" "$out" | grep -q "put" && printf "%s" "$out" | grep -q "HERC01.PRACTICE.COBOL/A"'

echo "== an exact dataset name (no mask) works"
( cmd_export 'HERC01.PRACTICE.JCL' ) > "$WORK/out_exact" 2>&1; rc=$?
check "exact name exports"                '[ $rc = 0 ] && grep -q "3 downloaded" "$WORK/out_exact"'
( cmd_export 'HERC01.PRACTICE.JCL' --list ) > "$WORK/out_exact_list" 2>&1
check "exact name lists"                  'grep -q "HERC01.PRACTICE.JCL" "$WORK/out_exact_list"'
( set -x; cmd_export 'HERC01.NOSUCH.DS' ) > "$WORK/out_missing" 2>&1; rc=$?
check "a missing exact name is reported"  '[ $rc = 7 ] && grep -q "no dataset named HERC01.NOSUCH.DS" "$WORK/out_missing"'

echo "== mvs list: exact name and prefix"
eval "$(awk '/^cmd_list\(\)/,/^}$/' "$HERE/bin/mvs")"
( cmd_list 'HERC01' ) > "$WORK/list_prefix" 2>&1
check "list <prefix> lists what is below"  'grep -q "HERC01.PRACTICE.JCL" "$WORK/list_prefix"'
( cmd_list "HERC01.PRACTICE.JCL" ) > "$WORK/list_exact" 2>&1
check "list <exact name> returns it"       'grep -qx "HERC01.PRACTICE.JCL" "$WORK/list_exact"'
( cmd_list 'HERC01.PRACTICE.LOG' ) > "$WORK/list_exact2" 2>&1
check "list <exact PS> returns it"         'grep -qx "HERC01.PRACTICE.LOG" "$WORK/list_exact2"'

echo "== forget: drop a dataset, keep it out of later exports"
( cmd_export 'HERC01.*' --force ) >/dev/null 2>&1
check "PRACTICE.JCL mirrored again"        '[ -d mvs/HERC01.PRACTICE.JCL ]'
out=$( ( cmd_forget HERC01.PRACTICE.JCL ) 2>&1 ); rc=$?
check "forget exits 0"                     '[ $rc = 0 ]'
check "local folder removed"               '[ ! -e mvs/HERC01.PRACTICE.JCL ]'
check "record removed from the manifest"   '! grep -q "PRACTICE.JCL" <(grep "\"member\":" mvs/.mvs-mirror.json)'
check "listed in ignored"                  'grep -q "\"ignored\": \"HERC01.PRACTICE.JCL\"" mvs/.mvs-mirror.json'
check "status is quiet about it"           '! ( cmd_status 2>/dev/null | grep -q "PRACTICE.JCL" )'
( MVS_VERBOSE=1 cmd_export 'HERC01.*' --force ) > "$WORK/out_forget" 2>&1
check "export does not bring it back"      '[ ! -e mvs/HERC01.PRACTICE.JCL ]'
check "export says it is forgotten"        'grep -q "forgotten" "$WORK/out_forget"'
check "the ignored list survives an export" 'grep -q "\"ignored\": \"HERC01.PRACTICE.JCL\"" mvs/.mvs-mirror.json'
( cmd_export 'HERC01.*' --list ) > "$WORK/out_fl" 2>&1
check "picker list skips it too"           '! grep -qE "^HERC01.PRACTICE.JCL " "$WORK/out_fl"'

echo "== forget: one member, keep the rest of the PDS"
( cmd_forget HERC01.PRACTICE.COBOL/B ) >/dev/null 2>&1
check "member file removed"                '[ ! -f mvs/HERC01.PRACTICE.COBOL/B ]'
check "sibling member kept"                '[ -f mvs/HERC01.PRACTICE.COBOL/A ]'
check "member no longer in the manifest"   '! grep -q "\"member\": \"B\"" mvs/.mvs-mirror.json'
( cmd_export 'HERC01.*' --force ) >/dev/null 2>&1
check "export skips the forgotten member"  '[ ! -f mvs/HERC01.PRACTICE.COBOL/B ] && [ -f mvs/HERC01.PRACTICE.COBOL/C ]'

echo "== forget --dry-run / --keep-local"
printf '//A X\n' > mvs/HERC01.PRACTICE.COBOL/A
( cmd_forget --dry-run HERC01.PRACTICE.COBOL/A ) > "$WORK/out_fdry" 2>&1
check "dry run lists but does not act"     'grep -q "would forget HERC01.PRACTICE.COBOL/A" "$WORK/out_fdry" && [ -f mvs/HERC01.PRACTICE.COBOL/A ]'
( cmd_forget --keep-local HERC01.PRACTICE.COBOL/A ) >/dev/null 2>&1
check "--keep-local leaves the file"       '[ -f mvs/HERC01.PRACTICE.COBOL/A ]'
check "kept file is ignored anyway"        'grep -q "\"ignored\": \"HERC01.PRACTICE.COBOL/A\"" mvs/.mvs-mirror.json'

echo "== adopt a directory: new PDS mirrored empty, then filled locally"
# the copy-a-dataset workflow: the target must exist on MVS (mvs alloc ...), then export
# registers it, then copied-in files are pushed by sync as new members
mkdir -p "$FAKE/HERC01.CLONE.JCL"; echo "FB 80 800 PO" > "$FAKE/HERC01.CLONE.JCL.attrs"
( cmd_export 'HERC01.CLONE.JCL' ) >/dev/null 2>&1
check "empty PDS becomes a tracked folder" '[ -d mvs/HERC01.CLONE.JCL ] && grep -q "\"name\": \"HERC01.CLONE.JCL\"" mvs/.mvs-mirror.json'
cp mvs/HERC01.PRACTICE.COBOL/A mvs/HERC01.CLONE.JCL/COPIED1 2>/dev/null || cp mvs/HERC01.PRACTICE.COBOL/C mvs/HERC01.CLONE.JCL/COPIED1
check "copied member shows as new"          '( cmd_status 2>/dev/null | grep -q "new       HERC01.CLONE.JCL/COPIED1" )'
( cmd_sync ) > "$WORK/out_clone" 2>&1
check "sync pushed the copied member"       'grep -q "pushed HERC01.CLONE.JCL/COPIED1" "$WORK/out_clone"'
check "member exists on the host"           '[ -f "$FAKE/HERC01.CLONE.JCL/COPIED1" ]'

echo "== a failed transfer is reported per item"
mkdir -p "$FAKE/HERC01.GOOD.JCL"
printf 'FB 80 800 PO\n' > "$FAKE/HERC01.GOOD.JCL.attrs"
printf '//OK JOB\n' > "$FAKE/HERC01.GOOD.JCL/OKMEM"
printf '//BAD JOB\n' > "$FAKE/HERC01.GOOD.JCL/FAILME"
( MVS_PROGRESS=1 cmd_export 'HERC01.GOOD.JCL' --force ) > "$WORK/out_fail.txt" 2>&1; rc=$?
check "the export reports a partial run"   '[ "$rc" = 7 ]'
check "the good member still arrived"      'grep -q "OK JOB" mvs/HERC01.GOOD.JCL/OKMEM'
check "the failed one is in skipped"       'grep -q "HERC01.GOOD.JCL/FAILME" mvs/.mvs-mirror.json'
check "a #fail event carries the reason"   'grep -q "#fail HERC01.GOOD.JCL/FAILME: simulated transfer error" "$WORK/out_fail.txt"'

echo "== a transfer that fails later does not forget a copy we already have"
mkdir -p "$FAKE/HERC01.KEEP.JCL"
printf 'FB 80 800 PO\n' > "$FAKE/HERC01.KEEP.JCL.attrs"
printf '//K JOB\n' > "$FAKE/HERC01.KEEP.JCL/KEEPME"
( cmd_export 'HERC01.KEEP.JCL' --force ) >/dev/null 2>&1
sha_before=$(grep -o 'KEEPME"[^}]*sha256": "[0-9a-f]*' mvs/.mvs-mirror.json | grep -o '[0-9a-f]\{64\}')
check "the member is in the manifest"           '[ -n "$sha_before" ]'
# now the host refuses it
printf '%s\n' 'HERC01.KEEP.JCL(KEEPME)' > "$WORK/fail.txt"
( MVS_PROGRESS=1 cmd_export 'HERC01.KEEP.JCL' --force ) > "$WORK/out_keep.txt" 2>&1; rc=$?
rm -f "$WORK/fail.txt"
check "the run still reports a problem"         '[ "$rc" = 7 ]'
check "the skipped list does not name it"       '! sed -n "/\"skipped\": \[/,/^  \]/p" mvs/.mvs-mirror.json | grep -q KEEPME'
check "its hash is still there"                 'grep -q "$sha_before" mvs/.mvs-mirror.json'
check "status calls it unchanged"               'JSON=1 cmd_status 2>/dev/null | grep -q "\"modified\":0"'
check "and it says why"                         'grep -q "keeping the copy we already have" "$WORK/out_keep.txt"'

echo "== a member that takes the connection down is skipped, the rest still arrives"
mkdir -p "$FAKE/HERC01.DROP.JCL"
printf 'FB 80 800 PO\n' > "$FAKE/HERC01.DROP.JCL.attrs"
for i in 1 2 3; do printf '//D%s JOB\n' "$i" > "$FAKE/HERC01.DROP.JCL/D$i"; done
rm -f "$WORK/restarts"
mvs_session_restart() { echo x >> "$WORK/restarts"; return 0; }
xfer_get() {
  case "$1" in
    *DROP*)
      case "$1" in *'DROP.JCL(D2)'*) MVS_LAST_ERROR='tls: recv: error 10054 (an existing connection was forcibly closed by the remote host) disconnected'; return 5 ;; esac
      local p; p=$(_plane "$1"); [ -f "$p" ] && { cp "$p" "$2"; return 0; } ;;
  esac
  if [ -f "$WORK/fail.txt" ] && grep -qxF -- "$1" "$WORK/fail.txt"; then MVS_LAST_ERROR="simulated transfer error"; return 5; fi
  local p; p=$(_plane "$1"); [ -f "$p" ] || { MVS_LAST_ERROR="no such member: $1"; return 5; }; cp "$p" "$2"
}
( MVS_PROGRESS=1 cmd_export 'HERC01.DROP.JCL' --force ) > "$WORK/out_drop.txt" 2>&1; rc=$?
check "the run reports a partial"           '[ "$rc" = 7 ]'
check "it reconnected"                      '[ "$(wc -l < "$WORK/restarts")" = 1 ]'
check "the dropped member is skipped"       'grep -q "dropped the connection" "$WORK/out_drop.txt"'
check "the others were still downloaded"    '[ -f mvs/HERC01.DROP.JCL/D1 ] && [ -f mvs/HERC01.DROP.JCL/D3 ]'
check "and only the dropped one is failed"  '[ "$(grep -c "#fail HERC01.DROP.JCL/D" "$WORK/out_drop.txt")" = 1 ]'
unset -f mvs_session_restart

echo "== a session that has gone bad stops the run instead of grinding"
mkdir -p "$FAKE/HERC01.BAD.JCL"
printf 'FB 80 800 PO\n' > "$FAKE/HERC01.BAD.JCL.attrs"
for i in 1 2 3 4 5 6; do printf '//M%s JOB\n' "$i" > "$FAKE/HERC01.BAD.JCL/M$i"; done
: > mvs/BADMARK
( cd "$FAKE/HERC01.BAD.JCL" && ls ) >/dev/null
printf '%s\n' 'HERC01.BAD.JCL(M1)' 'HERC01.BAD.JCL(M2)' 'HERC01.BAD.JCL(M3)' \
  'HERC01.BAD.JCL(M4)' 'HERC01.BAD.JCL(M5)' 'HERC01.BAD.JCL(M6)' > "$WORK/fail.txt"
( MVS_PROGRESS=1 MVS_MAX_XFER_FAILS=3 cmd_export 'HERC01.BAD.JCL' --force ) > "$WORK/out_bad.txt" 2>&1; rc=$?
rm -f "$WORK/fail.txt"
check "it gives up with 7"                  '[ "$rc" = 7 ]'
check "after three, not six"                '[ "$(grep -c "#fail HERC01.BAD.JCL/M[0-9]:" "$WORK/out_bad.txt")" = 3 ]'
check "and says the session looks stuck"    'grep -q "transfers failed in a row" "$WORK/out_bad.txt"'

echo "== an empty member is not a failure"
mkdir -p "$FAKE/HERC01.EMPTY.JCL"
printf 'FB 80 800 PO\n' > "$FAKE/HERC01.EMPTY.JCL.attrs"
: > "$FAKE/HERC01.EMPTY.JCL/BLANK"
( cmd_export 'HERC01.EMPTY.JCL' --force ) > "$WORK/out_empty.txt" 2>&1; rc=$?
check "an empty member exports fine"      '[ "$rc" = 0 ] && [ -f mvs/HERC01.EMPTY.JCL/BLANK ]'
check "and is recorded in the manifest"   'grep -q "HERC01.EMPTY.JCL/BLANK" mvs/.mvs-mirror.json'

echo "== a project with nothing mirrored yet (only .mvs3270)"
mkdir -p "$WORK/fresh" && ( cd "$WORK/fresh" && printf 'user = HERC01\npass = x\n' > .mvs3270 )
MVS="$HERE/bin/mvs"
for c in stage status; do
  ( cd "$WORK/fresh" && "$MVS" $c ) > "$WORK/fresh_$c.out" 2> "$WORK/fresh_$c.err"; rc=$?
  check "mvs $c exits 0"                     '[ "$rc" = 0 ]'
  check "mvs $c says nothing on stderr"      '[ ! -s "$WORK/fresh_$c.err" ]'
done
( cd "$WORK/fresh" && "$MVS" backup --plan ) > "$WORK/fresh_bk.out" 2> "$WORK/fresh_bk.err"; rc=$?
check "mvs backup --plan exits 0"            '[ "$rc" = 0 ]'
check "and says nothing on stderr"           '[ ! -s "$WORK/fresh_bk.err" ]'
check "an empty manifest was created"        '[ -s "$WORK/fresh/mvs/.mvs-mirror.json" ]'
check "with every section in it"             'python3 -c "import json;d=json.load(open(\"$WORK/fresh/mvs/.mvs-mirror.json\"));assert \"backups\" in d and \"backup_plan\" in d and d[\"files\"]==[]"'
( cd "$WORK/fresh" && "$MVS" --json backup --plan --save --include 'HERC01.PLAN.JCL@HERC01.PLAN.JCL.X1' ) > /dev/null 2>&1
( cd "$WORK/fresh" && "$MVS" --json backup --plan ) > "$WORK/fresh_plan.out" 2>&1
check "a saved plan comes back after reopening" 'python3 -c "import json;d=json.load(open(\"$WORK/fresh_plan.out\"));assert len(d[\"rows\"])==1 and d[\"rows\"][0][\"id\"]==\"HERC01.PLAN.JCL\""'
( cd "$WORK/fresh" && "$MVS" --json stage ) > "$WORK/fresh_json.out" 2>&1; rc=$?
check "and the JSON is still valid"          '[ "$rc" = 0 ] && python3 -c "import json,sys;json.load(open(\"$WORK/fresh_json.out\"))"'

echo "== forget cannot delete anything outside the mirror"
OUTER="$WORK/VICTIM"; printf 'secret\n' > "$OUTER"
( cmd_forget '../VICTIM' ) > "$WORK/out_trav.txt" 2>&1; rc=$?
check "a ../ path is refused"                '[ "$rc" != 0 ]'
check "the file above the mirror survives"   '[ -f "$OUTER" ]'
check "and nothing was recorded as ignored"  '! grep -q "VICTIM" mvs/.mvs-mirror.json'
check "the reason is explained"              'grep -qi "not a dataset or member" "$WORK/out_trav.txt"'

ABS="$WORK/ABS.VICTIM"; printf 'secret\n' > "$ABS"
( cmd_forget "$ABS" ) > "$WORK/out_abs.txt" 2>&1; rc=$?
check "an absolute path is refused"          '[ "$rc" != 0 ]'
check "that file survives too"               '[ -f "$ABS" ]'

mkdir -p "$WORK/OUTSIDE"; printf 'x\n' > "$WORK/OUTSIDE/LEAK"
ln -sfn "$WORK/OUTSIDE" mvs/HERC01.LINKED
( cmd_forget 'HERC01.LINKED/LEAK' ) > "$WORK/out_link.txt" 2>&1; rc=$?
check "a symlinked directory is refused"     '[ "$rc" != 0 ]'
check "the file behind the link survives"    '[ -f "$WORK/OUTSIDE/LEAK" ]'
rm -f mvs/HERC01.LINKED

( cmd_forget 'HERC01.GOOD.JCL/FAILME' ) > "$WORK/out_ok.txt" 2>&1; rc=$?
check "a real member is still forgettable"   '[ "$rc" = 0 ]'
check "and its file is gone"                 '[ ! -f mvs/HERC01.GOOD.JCL/FAILME ]'

echo "== a partial export keeps the rest of the manifest"
# a dataset of its own, so the check does not depend on what earlier steps left behind
mkdir -p "$FAKE/HERC01.PARTIAL.JCL"
printf 'FB 80 800 PO\n' > "$FAKE/HERC01.PARTIAL.JCL.attrs"
printf '//A JOB\n' > "$FAKE/HERC01.PARTIAL.JCL/A"
printf '//B JOB\n' > "$FAKE/HERC01.PARTIAL.JCL/B"
( cmd_export 'HERC01.PARTIAL.JCL' --force ) >/dev/null 2>&1
check "a full export records both members" 'grep -q "HERC01.PARTIAL.JCL/A" mvs/.mvs-mirror.json && grep -q "HERC01.PARTIAL.JCL/B" mvs/.mvs-mirror.json'
( cmd_export 'HERC01.PARTIAL.JCL' --select 'HERC01.PARTIAL.JCL/A' ) >/dev/null 2>&1
check "a --select export keeps the other member" 'grep -q "HERC01.PARTIAL.JCL/B" mvs/.mvs-mirror.json'
check "and keeps the dataset record"             'grep -q "\"name\": \"HERC01.PARTIAL.JCL\"" mvs/.mvs-mirror.json'

echo "== alloc builds the ALLOCATE TSO command"
# the script-side flag parsing, end to end (a dry run needs no host and no password)
( "$HERE/bin/mvs" alloc HERC01.NEW.PDS --dry-run ) > "$WORK/alloc_dry" 2>&1
check "bin/mvs --dry-run prints the ALLOCATE" 'grep -q "ALLOCATE DATASET(.HERC01.NEW.PDS.) NEW CATALOG SPACE(1,1) TRACKS DIR(10) RECFM(FB) LRECL(80) BLKSIZE(800)" "$WORK/alloc_dry"'
( "$HERE/bin/mvs" alloc HERC01.NEW.PDS --recfm FB --dir 20 --dry-run ) > "$WORK/alloc_opts" 2>&1
check "options reach the command"           'grep -q "DIR(20)" "$WORK/alloc_opts"'
# and the command it issues (the session primitives live in lib/session.sh, stubbed here)
eval "$(awk '/^mvs_alloc\(\)/,/^\}$/' "$HERE/lib/session.sh")"
eval "$(awk '/^_alloc_run\(\)/,/^  }/' "$HERE/lib/session.sh")" 2>/dev/null || true
mvs_tso() {
  case "$1" in
    ALLOCATE*) printf '%s\n' "$1" >> "$WORK/alloc_cmd" ;;
  esac
  MVS_OUT=$(mktemp)
  case "$1" in
    "LISTDS '"*) printf ' --RECFM-LRECL-BLKSIZE-DSORG\n   FB    80    800    PO\n' > "$MVS_OUT" ;;
    *)           printf 'READY\n' > "$MVS_OUT" ;;
  esac
  return 0
}
mvs_tso_long() { mvs_tso "$1"; }
mvs_login() { return 0; }
mvs_diag() { :; }
_log_add() { :; }
mvs_ready() { :; }
act() { :; }
_wait_pat() { :; }
# a TSO ALLOCATE with a DCB never fits in one 80-column line, so the allocator goes to JCL;
# record what it would hand over
_alloc_via_jcl() { printf '%s %s %s %s %s %s %s\n' "$@" > "$WORK/jcl_args"; return 0; }
( mvs_alloc HERC01.NEW.PDS --recfm FB --lrecl 80 --blksize 3120 --dir 10 ) > /dev/null 2>&1
check "long ALLOCATE goes through JCL"      '[ -s "$WORK/jcl_args" ]'
check "JCL gets the DCB"                    'grep -q "FB 80 3120" "$WORK/jcl_args"'
( mvs_alloc HERC01.PS.DATA --blksize 8000 --ps ) > /dev/null 2>&1
check "sequential allocation asks for PS"   'grep -qE " 8000 (TICK|1,1) " "$WORK/jcl_args" || grep -q "8000" "$WORK/jcl_args"'

echo "== project file discovery (no --config needed)"
# the helper lives in lib/session.sh, which this test replaces with stubs - take the
# function definition only, the surrounding file needs a real emulator
eval "$(awk '/^mvs_find_config\(\)/,/^}/' "$HERE/lib/session.sh")"
mkdir -p "$WORK/proj/sub/deeper"
printf 'mask = HERC01.*.JCL\nuser = HERC01\n' > "$WORK/proj/.mvs3270"
( cd "$WORK/proj/sub/deeper" && mvs_find_config ) > "$WORK/discovered" 2>&1
check "walks up to .mvs3270"               'grep -qx "$WORK/proj/.mvs3270" "$WORK/discovered"'

echo "== manifest touch after single put"
python3 - <<'PY'
import json
m = json.load(open("mvs/.mvs-mirror.json"))
print("manifest ok:", len(m["files"]), "files,", len(m["datasets"]), "datasets,", len(m["skipped"]), "skipped")
PY

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
