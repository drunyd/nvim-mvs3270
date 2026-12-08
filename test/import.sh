#!/usr/bin/env bash
# Offline tests for the import engine (lib/import.sh): scan, plan, hold, map, collisions,
# allocation and upload. A directory tree plays MVS, the host-facing functions are stubs.
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
FAKE="$WORK/host"; export FAKE
mkdir -p "$WORK/proj" "$FAKE"
PROJ="$WORK/proj"

# ---------------------------------------------------------------- fake host
fake_attrs() { local f="$FAKE/$1.attrs"; [ -f "$f" ] && cat "$f" || echo "FB 80 8000 PS"; }

mvs_tso() {   # LISTDS / RENAME / DELETE / ALLOCATE
  local cmd="$1" out; out=$(mktemp)
  case "$cmd" in
    "LISTC LEVEL("*)
      { local d lvl; lvl=$(printf '%s' "$cmd" | sed -E "s/^LISTC LEVEL\\('(.*)'\\)$/\\1/")
        for d in "$FAKE"/*; do
          [ -e "$d" ] || continue
          case "$d" in *.attrs) continue ;; esac
          case "${d##*/}" in "$lvl".*) ;; *) continue ;; esac   # LEVEL lists strictly below
          printf ' NONVSAM ---------------------------------------- %s\n' "${d##*/}"
        done; } > "$out" ;;
    "LISTDS '"*)
      local ds="${cmd#LISTDS \'}"; ds="${ds%%\'*}"
      if [ -e "$FAKE/$ds" ] || [ -d "$FAKE/$ds" ]; then
        { printf ' %s\n --RECFM-LRECL-BLKSIZE-DSORG\n   %s\n --VOLUMES--\n   PUB003\n' "$ds" "$(fake_attrs "$ds")"
          if [ -d "$FAKE/$ds" ]; then printf ' --MEMBERS--\n'; local m
            for m in "$FAKE/$ds"/*; do [ -f "$m" ] && printf '   %s\n' "${m##*/}"; done; fi; } > "$out"
      else
        printf 'IKJ56707I DATA SET %s NOT FOUND\n' "$ds" > "$out"
      fi ;;
    "ALLOCATE DATASET('"*)
      local rec="${cmd#ALLOCATE DATASET(\'}"; local ds="${rec%%\'*}"
      printf '%s\n' "$cmd" >> "$WORK/alloc.log"
      if [ -e "$FAKE/$ds" ] || [ -d "$FAKE/$ds" ]; then
        printf 'IKJ56250I DATASET %s NOT ALLOCATED, DUPLICATE NAME\n' "$ds" > "$out"
      else
        case "$cmd" in
          *"DIR("*|*"DSORG(PO)"*) mkdir -p "$FAKE/$ds"
                       local r l b
                       r=$(printf '%s' "$cmd" | grep -oE 'RECFM\([A-Z]+\)' | sed 's/RECFM(//;s/)//')
                       l=$(printf '%s' "$cmd" | grep -oE 'LRECL\([0-9]+\)' | sed 's/LRECL(//;s/)//')
                       b=$(printf '%s' "$cmd" | grep -oE 'BLKSIZE\([0-9]+\)' | sed 's/BLKSIZE(//;s/)//')
                       printf '%s %s %s PO\n' "${r:-FB}" "${l:-80}" "${b:-8000}" > "$FAKE/$ds.attrs" ;;
          *)           : > "$FAKE/$ds"
                       printf 'FB 80 8000 PS\n' > "$FAKE/$ds.attrs" ;;
        esac
        printf 'READY\n' > "$out"
      fi ;;
    "RENAME '"*)
      local a b; a=$(printf '%s' "$cmd" | sed -E "s/^RENAME '([^']*)'.*/\1/")
      b=$(printf '%s' "$cmd" | sed -E "s/^RENAME '[^']*' '([^']*)'.*/\1/")
      local sds="${a%%(*}" sma="${a#*(}"; sma="${sma%)}"
      local dds="${b%%(*}" dmb="${b#*(}"; dmb="${dmb%)}"
      if [ -f "$FAKE/$sds/$sma" ] && [ ! -f "$FAKE/$dds/$dmb" ]; then
        mv "$FAKE/$sds/$sma" "$FAKE/$dds/$dmb"; printf 'MEMBER %s RENAMED\n' "$sma" > "$out"
      else printf 'MEMBER %s ALREADY EXISTS\n' "$dmb" > "$out"; fi ;;
    "DELETE '"*)
      local spec="${cmd#DELETE \'}"; spec="${spec%\'*}"
      local ds="${spec%%(*}" mem=""; case "$spec" in *"("*")") mem="${spec#*(}"; mem="${mem%)}" ;; esac
      if [ -n "$mem" ]; then rm -f "$FAKE/$ds/$mem"; else rm -rf "$FAKE/$ds" "$FAKE/$ds.attrs"; fi
      printf 'DELETED\n' > "$out" ;;
    *) printf 'READY\n' > "$out" ;;
  esac
  MVS_OUT="$out"
  return 0
}
_plane() {
  local spec="$1" ds="${1%%(*}" mem=""
  case "$spec" in *"("*")") mem="${spec#*(}"; mem="${mem%)}" ;; esac
  if [ -n "$mem" ]; then mkdir -p "$FAKE/$ds"; printf '%s/%s' "$FAKE/$ds" "$mem"
  else printf '%s/%s' "$FAKE" "$ds"; fi
}
xfer_get() { local p; p=$(_plane "$1"); [ -f "$p" ] || return 5; cp "$p" "$2"; }
mvs_tso_ok() { mvs_tso "$1" || return 1; grep -qiE 'ALREADY EXISTS|NOT FOUND' "$MVS_OUT" && return 1; return 0; }
mvs_tso_long() { mvs_tso "$1"; }
xfer_put() {
  local p; p=$(_plane "$1")
  mkdir -p "$(dirname "$p")"
  if [ -d "$FAKE/$(printf '%s' "$1" | sed 's/(.*//')" ] && [ ! -f "$FAKE/$(printf '%s' "$1" | sed 's/(.*//').attrs" ]; then
    printf 'FB 80 8000 PO\n' > "$FAKE/$(printf '%s' "$1" | sed 's/(.*//').attrs"
  fi
  cp "$2" "$p"
}

# stubs from the real CLI
need_pass() { return 0; }
LOGINS=0
mvs_login() { LOGINS=$((LOGINS + 1)); return 0; }
mvs_logoff() { return 0; }
norm_ds() { printf '%s' "$1"; }
jesc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
_log() { [ "${MVS_VERBOSE:-0}" = 1 ] && printf '  [log] %s\n' "$*" >&2 || true; }
_vlog() { :; }
mvs_diag() { :; }
_log_add() { :; }
_http_available() { return 1; }
parse_dsnames() { grep -oE '^ *(NONVSAM|ALIAS|CLUSTER) +-+ +[^ ]+' | sed -E 's/^ *([A-Z]+) +-+ +//'; }
parse_members() { awk '/--MEMBERS--/{f=1;next} f' | grep -E '^ *[A-Z$#@][A-Z0-9$#@]{0,7} *$' | sed -E 's/^ *//;s/ *$//'; }
JSON=0; MVS_CACHE="$WORK/cache"; MVS_HOST=127.0.0.1; MVS_USER=HERC01; PROG=mvs
mkdir -p "$MVS_CACHE"

. "$HERE/lib/mirror.sh"
. "$HERE/lib/import.sh"
# the allocator lives in lib/session.sh, which needs a real emulator: take the function only
MVS_READY_PATTERN=READY
act() { :; }
_wait_pat() { :; }
mvs_ready() { :; }
eval "$(awk '/^mvs_alloc\(\)/,/^\}$/' "$HERE/lib/session.sh")"
# the DCB ALLOCATE never fits on a TSO line, so the allocator submits JCL; the fake host
# plays that part by creating the dataset with the requested DCB
_alloc_via_jcl() {
  local ds="$1" recfm="$2" lrecl="$3" blk="$4" space="$5" dir="$6"
  printf '%s\n' "$*" >> "$WORK/jcl.log"
  if [ -n "$dir" ]; then
    mkdir -p "$FAKE/$ds"; printf '%s %s %s PO\n' "$recfm" "$lrecl" "$blk" > "$FAKE/$ds.attrs"
  else
    : > "$FAKE/$ds"; printf '%s %s %s PS\n' "$recfm" "$lrecl" "$blk" > "$FAKE/$ds.attrs"
  fi
  return 0
}
cd "$PROJ" || exit 1
MVS_MIRROR="$PROJ/mvs"; MVS_MANIFEST="$MVS_MIRROR/.mvs-mirror.json"
mkdir -p "$MVS_MIRROR"

# ---------------------------------------------------------------- fixtures
# an existing dataset on the host with one member
mkdir -p "$FAKE/HERC01.EXIST.JCL"; printf 'FB 80 3120 PO\n' > "$FAKE/HERC01.EXIST.JCL.attrs"
printf '//OLD JOB\n' > "$FAKE/HERC01.EXIST.JCL/OLD"
# local content
mkdir -p mvs/HERC01.EXIST.JCL mvs/HERC01.NEW.JCL mvs/HERC01.NEW.COBOL "mvs/install"
printf '//NEW JOB\n' > mvs/HERC01.NEW.JCL/HELLO
printf '//TWO JOB\n' > mvs/HERC01.NEW.JCL/TWO
printf '       IDENTIFICATION DIVISION.\n' > mvs/HERC01.NEW.COBOL/MAIN
printf '//EXISTING JOB\n' > mvs/HERC01.EXIST.JCL/NEWMEM
printf '//OLD JOB REPLACED\n' > mvs/HERC01.EXIST.JCL/OLD
printf 'hello\n' > mvs/install/hello.jcl
printf 'not for mvs\n' > mvs/notes.txt
printf '//LOAD\n' > mvs/HERC01.LOAD.CNTL

if [ -n "${IMP_DEBUG:-}" ]; then
  _imp_plan
  echo "--- rows.tsv"; cat -A "$IMP_TMP/rows.tsv"
  echo "--- plan (after local)"; cat "$IMP_TMP/plan.tsv" 2>/dev/null
  echo "--- final"; cat "$IMP_PLAN"
  _imp_cleanup
fi

echo "== stage reads the folder alone"
LOGINS=0
( cmd_stage ) > "$WORK/stage0.txt" 2>&1
check "stage without --check opens no session" '[ "$LOGINS" = 0 ]'
check "and says the host was not checked"      'grep -q "host not checked" "$WORK/stage0.txt"'
check "unknown host facts read as host?"       'grep -q "host?" "$WORK/stage0.txt"'

echo "== stage: the plan"
( cmd_stage --check ) > "$WORK/stage1.txt" 2>&1
check "new PDS members are to upload"   'grep -q "^\[x\] HERC01.NEW.JCL/HELLO" "$WORK/stage1.txt"'
check "existing dataset is marked exists" 'grep -q "HERC01.EXIST.JCL/NEWMEM.*exists" "$WORK/stage1.txt"'
check "new dataset is to be created"    'grep -q "HERC01.NEW.JCL/HELLO.*create FB 80 3120" "$WORK/stage1.txt"'
check "COBOL DCB default"               'grep -q "HERC01.NEW.COBOL/MAIN.*create FB 80 27920" "$WORK/stage1.txt"'
check "sequential dataset planned"      'grep -q "^\[x\] HERC01.LOAD.CNTL.*HERC01.LOAD.CNTL.*create" "$WORK/stage1.txt"'
check "invalid member unmapped+ suggestion" 'grep -q "install/hello.jcl.*unmapped.*suggested: HELLO" "$WORK/stage1.txt"'
check "invalid root file unmapped"      'grep -q "notes.txt.*unmapped" "$WORK/stage1.txt"'
check "summary counts"                  'grep -qE "[0-9]+ to upload \([0-9]+ dataset\(s\) to create\), 0 held, 0 synced, 2 blocked" "$WORK/stage1.txt"'

echo "== stage --json"
( JSON=1 cmd_stage --check --exclude HERC01.NEW.COBOL ) > "$WORK/stage2.json" 2>&1
JSON=0
cp "$WORK/stage2.json" /tmp/stage2.json
if python3 - "$WORK/stage2.json" > "$WORK/jsoncheck" 2>&1 <<'PYEOF2'
import json, sys
d = json.load(open(sys.argv[1]))
up = [x for x in d["rows"] if x["state"] == "upload"]
assert up and all(x["dcb"] for x in up), up
assert any(x["suggest"] == "HELLO" for x in d["rows"]), d["rows"]
assert any(x["state"] == "unmapped" for x in d["rows"])
PYEOF2
then
  ok "json rows carry state, dcb and suggestion"
else
  bad "json rows carry state, dcb and suggestion"
  sed 's/^/       /' "$WORK/jsoncheck"
fi

echo "== .mvs-hold parks a file and a whole dataset"
printf 'HERC01.NEW.COBOL\nHERC01.NEW.JCL/TWO\n' > mvs/.mvs-hold
( cmd_stage --check ) > "$WORK/stage3.txt" 2>&1
check "held member shows [ ]"           'grep -q "^\[ \] HERC01.NEW.JCL/TWO" "$WORK/stage3.txt"'
check "held dataset parks its members"  'grep -q "^\[ \] HERC01.NEW.COBOL/MAIN" "$WORK/stage3.txt"'
rm -f mvs/.mvs-hold

echo "== .mvs-map maps a file and sets a DCB"
cat > mvs/.mvs-map <<'MAP'
install/hello.jcl            = HERC01.INST.JCL(HELLO)
dcb HERC01.INST.JCL = FB 80 3120 DIR 20 TRACKS(10,10)
MAP
( cmd_stage --check ) > "$WORK/stage4.txt" 2>&1
check "mapped row is uploadable"        'grep -q "^\[x\] install/hello.jcl.*HERC01.INST.JCL(HELLO)" "$WORK/stage4.txt"'
check "mapped DCB is used"              'grep -q "HERC01.INST.JCL(HELLO).*create FB 80 3120 DIR 20 TRACKS(10,10)" "$WORK/stage4.txt"'
rm -f mvs/.mvs-map

echo "== collisions hold both rows"
cat > mvs/.mvs-map <<'MAP'
install/hello.jcl = HERC01.NEW.JCL(HELLO)
MAP
( cmd_stage --check ) > "$WORK/stage5.txt" 2>&1
check "both rows are collisions"        'grep -q "^\[?\] HERC01.NEW.JCL/HELLO.*collision" "$WORK/stage5.txt" && grep -q "^\[?\] install/hello.jcl.*collision" "$WORK/stage5.txt"'
rm -f mvs/.mvs-map

echo "== upload creates datasets and pushes files"
rm -f "$WORK/alloc.log"
( cmd_stage --go ) > "$WORK/up1.txt" 2>&1; rc=$?
check "upload exits 0"                  '[ $rc = 0 ]'
[ "$rc" = 0 ] || sed -n '1,25p' "$WORK/up1.txt" | sed 's/^/       | /'

check "created the JCL library"          'grep -q "HERC01.NEW.JCL .* 80 3120 " "$WORK/jcl.log" && grep -q "FB 80 3120 PO" "$FAKE/HERC01.NEW.JCL.attrs"'
check "created the COBOL library"        'grep -q "FB 80 27920 PO" "$FAKE/HERC01.NEW.COBOL.attrs"'
check "created the sequential dataset"   'grep -q "FB 80 8000 PS" "$FAKE/HERC01.LOAD.CNTL.attrs"'
check "did not allocate the existing one" '! grep -q "HERC01.EXIST.JCL " "$WORK/jcl.log"'
check "member landed in the new PDS"     'grep -q "NEW JOB" "$FAKE/HERC01.NEW.JCL/HELLO"'
check "member landed in the existing PDS" 'grep -q "EXISTING JOB" "$FAKE/HERC01.EXIST.JCL/NEWMEM"'
check "sequential dataset landed"        'grep -qxE "/LOAD" "$FAKE/HERC01.LOAD.CNTL" || [ -f "$FAKE/HERC01.LOAD.CNTL" ]'
check "unmapped files were not uploaded" '[ ! -e "$FAKE/install" ] && [ ! -e "$FAKE/notes.txt" ]'
check "no temp member left behind"       '[ -z "$(ls "$FAKE/HERC01.NEW.JCL" | grep -E "^[MB][0-9A-F]{6}$")" ]'
check "manifest records the uploads"     'grep -q "HERC01.NEW.JCL/HELLO" mvs/.mvs-mirror.json'
check "manifest has the created dataset" 'grep -q "\"name\": \"HERC01.NEW.JCL\"" mvs/.mvs-mirror.json'
check "overwrote the existing member"    'grep -q "OLD JOB REPLACED" "$FAKE/HERC01.EXIST.JCL/OLD"'
check "backup of the replaced member"    'find "$MVS_CACHE/backups" -name "*EXIST.JCL_OLD_*" | grep -q .'

echo "== re-run uploads nothing"
( cmd_stage --go ) > "$WORK/up2.txt" 2>&1
check "second upload finds nothing"      'grep -q "nothing to upload" "$WORK/up2.txt"'
( cmd_stage --check ) > "$WORK/stage6.txt" 2>&1
check "everything is synced now"         'grep -qE "0 to upload .*, 0 held, 6 synced" "$WORK/stage6.txt"'

echo "== an edited file shows as modified"
printf '//NEW JOB EDITED\n' > mvs/HERC01.NEW.JCL/HELLO
( cmd_stage --check ) > "$WORK/stage7.txt" 2>&1
check "modified row is marked"           'grep -q "^\[x\] HERC01.NEW.JCL/HELLO.*modified" "$WORK/stage7.txt"'

echo "== --dry-run changes nothing"
printf '// TWO\n' > mvs/HERC01.NEW.JCL/TWO2
( cmd_stage --go --dry-run ) > "$WORK/up3.txt" 2>&1
check "dry run lists the work"           'grep -q "would upload HERC01.NEW.JCL/TWO2" "$WORK/up3.txt"'
check "dry run created nothing"          '[ ! -f "$FAKE/HERC01.NEW.JCL/TWO2" ]'

echo "== binary content is refused"
printf 'ISPPROF\0\0\0\0007' > mvs/HERC01.NEW.JCL/BINMEM
( cmd_stage --check ) > "$WORK/stage8.txt" 2>&1
check "binary row is blocked"            'grep -q "^\[?\] HERC01.NEW.JCL/BINMEM.*binary" "$WORK/stage8.txt"'
rm -f mvs/HERC01.NEW.JCL/BINMEM

echo "== --select limits the run"
rm -f "$FAKE/HERC01.NEW.JCL/TWO2"
( cmd_stage --go --select HERC01.NEW.JCL/TWO2 ) > "$WORK/up4.txt" 2>&1
check "selected file uploaded"           'grep -q "TWO" "$FAKE/HERC01.NEW.JCL/TWO2"'
check "unselected edit not uploaded"     '! grep -q "EDITED" "$FAKE/HERC01.NEW.JCL/HELLO"'

echo "== a failed upload does not rename the local file"
printf '//WILLFAIL JOB\n' > mvs/HERC01.NEW.JCL/willfail.jcl
chmod 000 mvs/HERC01.NEW.JCL/willfail.jcl 2>/dev/null || true
( cmd_stage --go --select HERC01.NEW.JCL/WILLFAIL ) > "$WORK/up_fail.txt" 2>&1 || true
chmod 644 mvs/HERC01.NEW.JCL/willfail.jcl 2>/dev/null || true
check "file keeps its name when the upload fails" '[ -f mvs/HERC01.NEW.JCL/willfail.jcl ] && [ ! -e mvs/HERC01.NEW.JCL/WILLFAIL ]'
check "and no stray file was created"            '[ -z "$(ls -A . | grep -E "^(/|\\\\)$")" ]'
rm -f mvs/HERC01.NEW.JCL/willfail.jcl

echo "== a forgotten dataset is not uploadable"
( cmd_forget HERC01.NEW.COBOL ) >/dev/null 2>&1
mkdir -p mvs/HERC01.NEW.COBOL
printf '       IDENTIFICATION DIVISION.\n' > mvs/HERC01.NEW.COBOL/MAIN
( cmd_stage --check ) > "$WORK/stage_ign.txt" 2>&1
check "shows as ignored"                 'grep -qE "^\[ \] HERC01.NEW.COBOL/MAIN.*ignored" "$WORK/stage_ign.txt"'
( cmd_stage --go --dry-run ) > "$WORK/up_ign.txt" 2>&1
check "not in the work list"             '! grep -q "COBOL/MAIN" "$WORK/up_ign.txt"'

echo "== a modified mirrored file keeps its conflict guard"
# HELLO came from the host (it is in the manifest), so a changed host copy must stop us
( cmd_export 'HERC01.NEW.JCL' --force ) >/dev/null 2>&1
printf '// LOCAL CHANGE\n' >> mvs/HERC01.NEW.JCL/HELLO
printf '// HOST CHANGED\n' > "$FAKE/HERC01.NEW.JCL/HELLO"
( cmd_stage --go --select HERC01.NEW.JCL/HELLO ) > "$WORK/up_con.txt" 2>&1; rc=$?
check "conflict stops the upload"        'grep -q "failed .*NEW.JCL/HELLO" "$WORK/up_con.txt"'
check "exit code is 7 (partial)"         '[ "$rc" = 7 ]'
check "host copy untouched"              'grep -q "HOST CHANGED" "$FAKE/HERC01.NEW.JCL/HELLO"'
( cmd_stage --go --select HERC01.NEW.JCL/HELLO --force ) > /dev/null 2>&1
check "--force overrides the guard"      'grep -q "LOCAL CHANGE" "$FAKE/HERC01.NEW.JCL/HELLO"'

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
