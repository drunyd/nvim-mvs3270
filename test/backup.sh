#!/usr/bin/env bash
# Offline test of `mvs backup` (host-side copies): JCL shape, the guards, the manifest record
# and the `--list` host scan. A fake TSO answers from a table; nothing touches 3270.
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export MVS_CACHE="$WORK/cache"; mkdir -p "$MVS_CACHE"

. "$HERE/lib/session.sh" 2>/dev/null
. "$HERE/lib/mirror.sh"
. "$HERE/lib/backup.sh"

# ---------------------------------------------------------------- fakes
MVS_USER=HERC01 MVS_OUT="$WORK/out" JSON=0 MVS_VERBOSE=0
MVS_MANIFEST=""
need_pass() { return 0; }
mvs_login() { return 0; }
_log() { :; }
_log_add() { :; }
_vlog() { :; }
mvs_diag() { :; }
jesc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
parse_members() { awk 'NR>2 { print $1 }' | grep -E '^[A-Z0-9@#$]{1,8}$'; }
_http_available() { return 1; }
_console_log() { :; }
_alloc_carrier() { printf 'HERC01.CARRIER.JCL'; }
xfer_put() { cp "$2" "$WORK/uploaded.jcl"; return 0; }
# what LISTDS knows: the fixed table plus whatever the submitted job "created"
: > "$WORK/targets"
: > "$WORK/vsam_created"
attrs_of() {  # <ds> -> "recfm lrecl blksize dsorg" from the table or from a created target
  local ds="$1" line src
  for line in "${DS_ATTRS[@]}"; do
    [ "${line%%|*}" = "$ds" ] && { printf '%s' "${line#*|}"; return 0; }
  done
  src=$(awk -F'|' -v d="$ds" '$1 == d { print $2 }' "$WORK/targets")
  [ -n "$src" ] || return 1
  for line in "${DS_ATTRS[@]}"; do
    [ "${line%%|*}" = "$src" ] && { printf '%s' "${line#*|}"; return 0; }
  done
  return 1
}
members_of() { # <ds> - a created target has the same members as its source
  local ds="$1" src line
  for line in "${DS_MEMBERS[@]}"; do [ "${line%%|*}" = "$ds" ] && { printf '%s' "${line#*|}"; return 0; }; done
  src=$(awk -F'|' -v d="$ds" '$1 == d { print $2 }' "$WORK/targets")
  [ -n "$src" ] || return 1
  for line in "${DS_MEMBERS[@]}"; do [ "${line%%|*}" = "$src" ] && { printf '%s' "${line#*|}"; return 0; }; done
  return 1
}
_progress() {
  [ "${MVS_PROGRESS:-0}" = 1 ] || return 0
  local ev="$1"; shift
  printf '#%s %s\n' "$ev" "$*" >&2
}

DS_ATTRS=(
  "HERC01.LOADLIB|U|0|6144|PO"
  "HERC01.PLAIN.JCL|FB|80|3120|PO"
  "HERC01.SEQ.DATA|FB|80|8000|PS"
)
DS_MEMBERS=( "HERC01.LOADLIB|MODA MODB" "HERC01.PLAIN.JCL|ONE TWO" )
# (an existing target is just another dataset in the table)
DS_ATTRS+=( "HERC01.LOADLIB.D260101|FB|80|3120|PO" )


# VSAM clusters the fake host knows: name|TYPE|KEYLEN|AVGLRECL|MAXLRECL|REC-TOTAL|VOLSER
VSAM_ENTRIES=(
  "HERC01.VS.KSDS|KSDS|8|80|80|5|TSO001"
  "HERC01.VS.ESDS|ESDS|0|80|80|12|TSO001"
  "HERC01.VS.RRDS|RRDS|0|40|40|3|TSO001"
)
VSAM_OTHER=( "HERC01.VS.AIX|AIX" "HERC01.VS.PATH|PATH" "HERC01.VS.DATA|DATA" "HERC01.VS.INDEX|INDEX" )

# a LISTCAT ALL listing shaped like the real one (the values live in the DATA section)
vsam_listing() { # <name>
  local name="$1" line
  for line in "${VSAM_ENTRIES[@]}" $(cat "$WORK/vsam_created" 2>/dev/null); do
    [ "${line%%|*}" = "$name" ] || continue
    local t k a m r v
    IFS='|' read -r _ t k a m r v <<<"$line"
    printf ' CLUSTER ------- %s\n' "$name"
    printf '      ASSOCIATIONS\n'
    printf '        DATA-----VSAMDSET.DATA.%s\n' "$name"
    case "$t" in KSDS) printf '        INDEX----VSAMDSET.INDEX.%s\n' "$name" ;; esac
    printf '    DATA ------- VSAMDSET.DATA.%s\n' "$name"
    printf '      ATTRIBUTES\n'
    printf '        KEYLEN----------------%s     AVGLRECL--------------%s     BUFSPACE------5120\n' "$k" "$a"
    printf '        RKP--------------------0     MAXLRECL--------------%s     EXCPEXIT------(NULL)\n' "$m"
    case "$t" in
      KSDS) printf '        SHROPTNS(1,3)   RECOVERY     SUBALLOC         NOERASE     INDEXED\n' ;;
      ESDS) printf '        SHROPTNS(1,3)   RECOVERY     SUBALLOC         NOERASE     NONINDEXED\n' ;;
      RRDS) printf '        SHROPTNS(1,3)   RECOVERY     SUBALLOC         NOERASE     NUMBERED\n' ;;
    esac
    printf '      STATISTICS\n'
    printf '        REC-TOTAL--------------%s     SPLITS-CI--------------0     EXCPS---------7\n' "$r"
    printf '      VOLUME\n'
    printf '        VOLSER------------%s     PHYREC-SIZE---------4096\n' "$v"
    case "$t" in
      KSDS) printf '    INDEX ------ VSAMDSET.INDEX.%s\n      ATTRIBUTES\n' "$name"
            printf '        KEYLEN----------------%s     AVGLRECL---------------0\n' "$k" ;;
    esac
    return 0
  done
  return 1
}

mvs_tso() { # <command>
  local cmd="$1" ds line attrs
  : > "$MVS_OUT"
  case "$cmd" in
    "LISTCAT ENTRIES('"*"') NAME")
      ds=${cmd#LISTCAT ENTRIES(\'}; ds=${ds%%\'*}; ds=${ds%) NAME}
      if vsam_listing "$ds" >/dev/null; then
        printf ' CLUSTER ------- %s\n      IN-CAT --- SYS1.UCAT\n' "$ds" > "$MVS_OUT"; return 0
      fi
      for line in "${VSAM_OTHER[@]}"; do
        [ "${line%%|*}" = "$ds" ] || continue
        printf ' %s ---- %s\n      IN-CAT --- SYS1.UCAT\n' "${line#*|}" "$ds" > "$MVS_OUT"; return 0
      done
      if [ -n "$(attrs_of "$ds" 2>/dev/null)" ] || awk -F'|' -v d="$ds" '$1 == d { f=1 } END { exit(f ? 0 : 1) }' "$WORK/targets"; then
        printf ' NONVSAM ------- %s\n      IN-CAT --- SYS1.UCAT\n' "$ds" > "$MVS_OUT"; return 0
      fi
      printf ' ENTRY %s NOT FOUND+\n ** %s NOT LISTED\n' "$ds" "$ds" > "$MVS_OUT"
      return 8 ;;
    "LISTCAT ENTRIES('"*"') ALL")
      ds=${cmd#LISTCAT ENTRIES(\'}; ds=${ds%%\'*}; ds=${ds%) ALL}
      if vsam_listing "$ds" > "$MVS_OUT"; then return 0; fi
      return 8 ;;
    "LISTDS '"*"' MEMBERS")
      ds=${cmd#LISTDS \'}; ds=${ds%%\'*}
      local mems
      if mems=$(members_of "$ds"); then
        printf '\n RECFM-LRECL-BLKSIZE-DSORG\n\n' > "$MVS_OUT"
        printf ' MEMBERS FOR %s\n' "$ds" >> "$MVS_OUT"
        printf '   %s\n' $mems >> "$MVS_OUT"
        return 0
      fi
      return 8 ;;
    "LISTDS '"*"'"|"LISTDS "*)
      ds=${cmd#LISTDS \'}; ds=${ds%%\'*}
      if attrs=$(attrs_of "$ds"); then
        printf '\n %s --RECFM-LRECL-BLKSIZE-DSORG\n' "$ds" > "$MVS_OUT"
        printf '  %s  %s  %s  %s\n' "${attrs%%|*}" "$(echo "$attrs" | cut -d'|' -f2)" \
          "$(echo "$attrs" | cut -d'|' -f3)" "$(echo "$attrs" | cut -d'|' -f4)" >> "$MVS_OUT"
        return 0
      fi
      printf ' DATA SET %s NOT FOUND\n' "$ds" > "$MVS_OUT"
      return 8 ;;
    "LISTC LEVEL('"*"')")
      ds=${cmd#LISTC LEVEL(\'}; ds=${ds%%\'*}
      for line in "${DS_MEMBERS[@]}"; do :; done
      printf '\n' > "$MVS_OUT"
      if [ "$ds" = "HERC01" ]; then
        for line in "${DS_ATTRS[@]}"; do
          printf ' NONVSAM ------- %s\n      IN-CAT --- SYS1.UCAT\n' "${line%%|*}" >> "$MVS_OUT"
        done
        # today's target of the LOADLIB, as the catalog would report it
        printf ' NONVSAM ------- HERC01.LOADLIB.D%s\n      IN-CAT --- SYS1.UCAT\n' "$(date +%y%m%d)" >> "$MVS_OUT"
        return 0
      fi
      if [ "$ds" = "HERC01.LOADLIB" ]; then
        printf ' NONVSAM ------- HERC01.LOADLIB.D261208\n      IN-CAT --- SYS1.UCAT\n' >> "$MVS_OUT"
        printf ' NONVSAM ------- HERC01.LOADLIB.D261201\n      IN-CAT --- SYS1.UCAT\n' >> "$MVS_OUT"
        printf ' NONVSAM ------- HERC01.LOADLIB.SAVE.MODA\n      IN-CAT --- SYS1.UCAT\n' >> "$MVS_OUT"
      fi
      return 0 ;;
    "SUBMIT '"*)
      # the job "runs": every DSN=…,DCB=… pair in the JCL becomes an existing dataset
      awk '/DSN=/ { dsn=""; for (i=1;i<=NF;i++) if ($i ~ /^DSN=/) { dsn=$i; sub(/^DSN=/,"",dsn); sub(/,.*$/,"",dsn) } }
           /DCB=/ { for (i=1;i<=NF;i++) if ($i ~ /^DCB=/) { dcb=$i; sub(/^DCB=/,"",dcb); sub(/,.*$/,"",dcb) }
                     if (dsn != "" && dcb != "") print dsn "|" dcb }' "$WORK/uploaded.jcl" >> "$WORK/targets"
      # VSAM: DEFINE CLUSTER (NAME(x) ... MODEL(y)) becomes a cluster with the model's attributes
      awk '/DEFINE CLUSTER/ { def=1 }
           def && /MODEL\(/ { m=$0; sub(/.*MODEL\(/,"",m); sub(/\).*/,"",m); model=m }
           def && /  DEFINE CLUSTER \(NAME\(/ { n=$0; sub(/.*NAME\(/,"",n); sub(/\).*/,"",n); cand=n }
           def && /^\/\*/ { if (cand != "" && model != "") print cand "|" model; cand=""; model=""; def=0 }' \
        "$WORK/uploaded.jcl" > "$WORK/vdef"
      while IFS='|' read -r newn modeln; do
        [ -n "$newn" ] || continue
        for line in "${VSAM_ENTRIES[@]}" $(cat "$WORK/vsam_created" 2>/dev/null); do
          [ "${line%%|*}" = "$modeln" ] || continue
          IFS='|' read -r _ t k a m r v <<<"$line"
          printf '%s|%s|%s|%s|%s|%s|%s\n' "$newn" "$t" "$k" "$a" "$m" "$r" "$v" >> "$WORK/vsam_created"
        done
      done < "$WORK/vdef"
      rm -f "$WORK/vdef"
      printf ' IKJ56250I JOB HERC01A(JOB00042) SUBMITTED\n' > "$MVS_OUT"
      return 0 ;;
    "DELETE '"*|"LISTC ENTRY("*)
      return 0 ;;
  esac
  return 8
}

PROJ="$WORK/proj"; mkdir -p "$PROJ/mvs"
MVS_MIRROR="$PROJ/mvs"; MVS_MANIFEST="$MVS_MIRROR/.mvs-mirror.json"
cat > "$MVS_MANIFEST" <<'JSON'
{
  "version": 1,
  "root": "mvs",
  "generated": "2026-12-08T00:00:00Z",
  "datasets": [
    {"name": "HERC01.LOADLIB", "kind": "PO", "recfm": "U", "lrecl": "0", "blksize": "6144", "volser": "TSO001"}
  ],
  "files": [
    {"id": "HERC01.LOADLIB/MODA", "ds": "HERC01.LOADLIB", "member": "MODA", "kind": "MEM", "sha256": "aa", "bytes": 10, "synced_at": "2026-12-08T00:00:00Z"}
  ],
  "skipped": [
    {"skipped": "HERC01.BIN", "reason": "recfm=U"}
  ],
  "ignored": [
    {"ignored": "HERC01.OLD", "reason": "gone"}
  ],
  "backups": [
    {"id": "HERC01.LOADLIB", "to": "HERC01.LOADLIB.D261205", "at": "2026-12-05T09:00:00Z", "job": "JOB00001", "ok": true}
  ]
}
JSON

run_backup() { ( cd "$PROJ" && cmd_backup "$@" ); }
run_restore() { ( cd "$PROJ" && cmd_restore "$@" ); }

echo "== the plan and the JCL"
out=$(BACKUP_SUFFIX='D%y%m%d' run_backup HERC01.LOADLIB --dry-run 2>&1)
[ -n "${BKP_DEBUG:-}" ] && { echo "--- dry-run output:"; printf '%s\n' "$out"; }
check "PO goes through IEBCOPY"              'printf "%s" "$out" | grep -q "EXEC PGM=IEBCOPY"'
check "it copies an entire PDS"              'printf "%s" "$out" | grep -q "COPY INDD=IN,OUTDD=OUT"'
check "the target carries the suffix"        'printf "%s" "$out" | grep -q "HERC01.LOADLIB.D$(date +%y%m%d)"'
check "the volume comes from the source"     'printf "%s" "$out" | grep -q "VOL=REF=HERC01.LOADLIB"'
check "the DCB comes from the source"        'printf "%s" "$out" | grep -q "DCB=HERC01.LOADLIB"'
check "a new dataset gets space"             'printf "%s" "$out" | grep -q "SPACE=(CYL"'

out=$(run_backup HERC01.SEQ.DATA --dry-run 2>&1)
check "PS goes through IEBGENER"             'printf "%s" "$out" | grep -q "EXEC PGM=IEBGENER"'
check "with SYSUT1/SYSUT2"                   'printf "%s" "$out" | grep -q "SYSUT2"'

echo "== guards"
out=$(run_backup HERC01.LOADLIB@HERC01.LOADLIB.D260101 --dry-run 2>&1); rc=$?
check "an existing target is skipped"        'printf "%s" "$out" | grep -q "already exists"'
check "and the run says nothing to do"       'printf "%s" "$out" | grep -q "nothing to do"'
check "it exits 7 when nothing could be done" '[ "$rc" = 7 ]'

out=$(run_backup HERC01.LOADLIB@HERC01.LOADLIB.THIS.DAILY.BACKUP.WITH.A.LONG.NAME --dry-run 2>&1)
check "an invalid target name is refused"    'printf "%s" "$out" | grep -qi "not a valid dataset name"'

out=$(run_backup HERC01.LOADLIB@HERC01.LOADLIB --dry-run 2>&1)
check "a target equal to the source is refused" 'printf "%s" "$out" | grep -qi "target is the dataset itself"'

out=$(run_backup HERC01.NOSUCH --dry-run 2>&1)
check "a missing dataset is refused"         'printf "%s" "$out" | grep -qi "not catalogued"'

out=$(run_backup HERC01.LOADLIB@HERC01.BKPME.X1 --suffix '' --dry-run 2>&1)
check "an explicit target overrides the suffix" 'printf "%s" "$out" | grep -q "DSN=HERC01.BKPME.X1"'

echo "== submit and record"
: > "$WORK/uploaded.jcl"
out=$(run_backup HERC01.LOADLIB@HERC01.BKPME.D261208 2>&1); rc=$?
[ -n "${BKP_DEBUG:-}" ] && { echo "--- submit output:"; printf '%s\n' "$out"; echo "--- targets:"; cat "$WORK/targets"; }
check "the job is submitted"                 'test -s "$WORK/uploaded.jcl"'
check "the carrier receives JCL, not data"   'grep -q "EXEC PGM=IEBCOPY" "$WORK/uploaded.jcl"'
check "the job id is reported"               'printf "%s" "$out" | grep -q "JOB00042"'
check "the copy is verified and ok"          'printf "%s" "$out" | grep -q "1 ok, 0 failed"'
check "it exits 0"                           '[ "$rc" = 0 ]'

check "the manifest records the backup"      'grep -q "\"to\": \"HERC01.BKPME.D261208\"" "$MVS_MANIFEST"'
check "the record carries the job id"        'grep -q "\"job\": \"JOB00042\"" "$MVS_MANIFEST"'
check "the files section survived"           'grep -q "HERC01.LOADLIB/MODA" "$MVS_MANIFEST"'
check "the old backup is still recorded"     'grep -q "HERC01.LOADLIB.D261205" "$MVS_MANIFEST"'
check "the manifest is still valid JSON"     'python3 -c "import json,sys; json.load(open(\"$MVS_MANIFEST\"))"'
check "no bogus backups from file records"   '[ "$(grep -c "\"to\": " "$MVS_MANIFEST")" = 2 ]'

echo "== the panel's list (local, then saved)"
out=$(run_backup --plan 2>&1)
check "the plan starts from the manifest (one earlier backup)" 'printf "%s" "$out" | grep -q "HERC01.LOADLIB"'
out=$(run_backup --plan --save --include 'HERC01.PLAIN.JCL@HERC01.PLAIN.JCL.X1=n' 2>&1)
check "an include can add a dataset with a target"            'printf "%s" "$out" | grep -q "HERC01.PLAIN.JCL.X1"'
check "it is still visible in this session"                   'printf "%s" "$out" | grep -q "HERC01.PLAIN.JCL"'
check "an un-picked row is NOT saved"                         '! grep -q "HERC01.PLAIN.JCL" "$MVS_MANIFEST"'
out=$(run_backup --plan 2>&1)
check "reopening does not show the un-picked row"             '! printf "%s" "$out" | grep -q "HERC01.PLAIN.JCL"'

out=$(run_backup --plan --save --include 'HERC01.SEQ.DATA@HERC01.SEQ.DATA.X1=w' 2>&1)
check "a picked row is saved"                                 'grep -q "\"target\": \"HERC01.SEQ.DATA.X1\"" "$MVS_MANIFEST"'
out=$(run_backup --plan 2>&1)
check "and it comes back after reopening"                     'printf "%s" "$out" | grep -q "HERC01.SEQ.DATA.X1"'

out=$(run_backup --plan --check --save 2>&1)
check "checking marks the existing target"                    'printf "%s" "$out" | grep -qE "^\* HERC01.LOADLIB .*exists"'
check "the check is saved"                                    'grep -q "\"exists\": true" "$MVS_MANIFEST"'
check "json rows carry the state"                             '( JSON=1 run_backup --plan ) | python3 -c "import json,sys; d=json.load(sys.stdin); assert d[\"rows\"]; assert any(r[\"id\"]==\"HERC01.LOADLIB\" for r in d[\"rows\"]); assert \"backups\" in d"'

echo "== VSAM clusters"
out=$(BACKUP_SUFFIX='D%y%m%d' run_backup HERC01.VS.KSDS --dry-run 2>&1)
check "a KSDS is planned through IDCAMS"      'printf "%s" "$out" | grep -q "EXEC PGM=IDCAMS"'
check "the copy is a cluster with MODEL(src)" 'printf "%s" "$out" | grep -q "MODEL(HERC01.VS.KSDS)"'
check "and the source's volume"               'printf "%s" "$out" | grep -q "VOLUMES(TSO001)"'
check "then REPRO copies the records"         'printf "%s" "$out" | grep -q "REPRO INFILE(IN) OUTFILE(OUT)"'
check "the target carries the suffix"         'printf "%s" "$out" | grep -q "NAME(HERC01.VS.KSDS.D$(date +%y%m%d))"'
check "no IEBCOPY for a VSAM cluster"         '! printf "%s" "$out" | grep -q IEBCOPY'

out=$(run_backup HERC01.VS.ESDS --dry-run 2>&1)
check "an ESDS is backed up the same way"     'printf "%s" "$out" | grep -q "MODEL(HERC01.VS.ESDS)"'
out=$(run_backup HERC01.VS.RRDS --dry-run 2>&1)
check "an RRDS too"                           'printf "%s" "$out" | grep -q "MODEL(HERC01.VS.RRDS)"'

out=$(run_backup HERC01.VS.AIX --dry-run 2>&1)
check "an AIX cluster is skipped with a reason" 'printf "%s" "$out" | grep -qi "alternate index"'
out=$(run_backup HERC01.VS.PATH --dry-run 2>&1)
check "a PATH is skipped"                     'printf "%s" "$out" | grep -qi "PATH"'
out=$(run_backup HERC01.VS.DATA --dry-run 2>&1)
check "a DATA component is skipped"           'printf "%s" "$out" | grep -qi "component"'

echo "== VSAM backup and restore, end to end"
: > "$WORK/uploaded.jcl"
out=$(run_backup 'HERC01.VS.KSDS@HERC01.VS.KSDS.D261216' 2>&1); rc=$?
check "the VSAM backup job is submitted"      'grep -q "DEFINE CLUSTER (NAME(HERC01.VS.KSDS.D261216)" "$WORK/uploaded.jcl"'
check "the job carries the REPRO step"        'grep -q "REPRO INFILE(IN) OUTFILE(OUT)" "$WORK/uploaded.jcl"'
check "the VSAM copy is verified (attributes + record count)" 'printf "%s" "$out" | grep -q "1 ok, 0 failed"'
check "and exits 0"                           '[ "$rc" = 0 ]'
check "the manifest records the VSAM backup"  'grep -q "\"to\": \"HERC01.VS.KSDS.D261216\"" "$MVS_MANIFEST"'

out=$(run_restore HERC01.VS.KSDS --from HERC01.VS.KSDS.D261216 --name HERC01.VS.REST --dry-run 2>&1)
[ -n "${BKP_DEBUG:-}" ] && { echo "--- restore out:"; printf '%s\n' "$out"; }
check "restore targets a new cluster"         'printf "%s" "$out" | grep -q "NAME(HERC01.VS.REST)"'
check "restore copies from the backup"        'printf "%s" "$out" | grep -q "IN       DD DSN=HERC01.VS.KSDS.D261216"'
check "and does not delete anything"          '! printf "%s" "$out" | grep -q "DELETE"'

out=$(run_restore HERC01.VS.KSDS --from HERC01.VS.KSDS.D261216 --replace --dry-run 2>&1)
check "restore over the original deletes it first" 'printf "%s" "$out" | grep -q "DELETE HERC01.VS.KSDS CLUSTER"'
check "then redefines it from the backup"     'printf "%s" "$out" | grep -q "MODEL(HERC01.VS.KSDS.D261216)"'

out=$(run_restore HERC01.VS.KSDS --from HERC01.VS.KSDS.D261216 2>&1); rc=$?
check "restore over an existing dataset is refused" '[ "$rc" != 0 ]'
check "and says to use --replace"             'printf "%s" "$out" | grep -q -- "--replace"'

out=$(run_restore HERC01.VS.KSDS --from HERC01.VS.KSDS.D261216 --name HERC01.VS.REST 2>&1); rc=$?
check "restore to a free name runs"           '[ "$rc" = 0 ]'
check "and verifies the result"               'printf "%s" "$out" | grep -q "restore: .*ok"'

echo "== the host scan behind 'l'"
out=$(run_backup --list HERC01.LOADLIB 2>&1)
check "it finds backups below the dataset"   'printf "%s" "$out" | grep -q "HERC01.LOADLIB.D261208"'
check "and older ones too"                   'printf "%s" "$out" | grep -q "HERC01.LOADLIB.D261201"'
check "it ignores names that are not backups" '! printf "%s" "$out" | grep -q "SAVE.MODA"'

echo
printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
