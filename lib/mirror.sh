#!/usr/bin/env bash
# Project mirror: keep a set of MVS datasets as plain local files and push them back.
# Sourced by bin/mvs. Every bulk command runs inside ONE session (one logon), because
# a fresh session costs ~2 s and a mirror can hold hundreds of transfers.
#
# Mapping:  PDS  -> directory named with the full dotted name, members -> files
#           SEQ  -> file named with the full dotted name
# Metadata: <mirror root>/.mvs-mirror.json  (line-oriented JSON, one record per line,
#           written by us and parsed with fixed patterns - no jq dependency)


# Progress/cancel primitives live in lib/session.sh; when this module is used on its own
# (the offline tests do), these fallbacks keep the same contract.
if ! command -v _progress >/dev/null 2>&1; then
  _progress() {
    [ "${MVS_PROGRESS:-0}" = 1 ] || return 0
    local ev="$1"; shift
    printf '#%s %s\n' "$ev" "$*" >&2
    return 0
  }
fi
if ! command -v _cancel_requested >/dev/null 2>&1; then
  _cancel_requested() { [ -n "${MVS_CANCEL_FILE:-}" ] && [ -e "$MVS_CANCEL_FILE" ]; }
fi
# A transfer can take the whole connection down (the host drops the TLS session mid-transfer);
# then every later Transfer fails with a bare "error" because there is no session any more.
_mvs_connection_lost() { # _mvs_connection_lost <reason>
  printf '%s' "${1:-}" | grep -qiE '10054|forcibly closed|connection reset|broken pipe|disconnected|not connected|socket'
}
command -v mvs_session_restart >/dev/null 2>&1 || mvs_session_restart() { return 1; }

MVS_MIRROR=${MVS_MIRROR:-mvs}                 # mirror root, relative to the cwd
MVS_MANIFEST=""                               # resolved by mirror_init
MVS_MIRROR_AUTOSAVE=${MVS_MIRROR_AUTOSAVE:-1}
MIRROR_TMP=""

# ------------------------------------------------------------------ small utils
_mf_mkdir_tmp() {
  [ -n "$MIRROR_TMP" ] && return 0
  MIRROR_TMP=$(mktemp -d "${TMPDIR:-/tmp}/mvs.mirror.XXXXXX")
  : > "$MIRROR_TMP/datasets.tsv"
  : > "$MIRROR_TMP/files.tsv"
  : > "$MIRROR_TMP/skipped.tsv"
  : > "$MIRROR_TMP/ignored.tsv"
  : > "$MIRROR_TMP/backups.tsv"
  : > "$MIRROR_TMP/plan.tsv"
}

_mf_cleanup_tmp() { [ -n "$MIRROR_TMP" ] && rm -rf "$MIRROR_TMP"; MIRROR_TMP=""; }

# An id is a dataset name or DS/MEMBER - nothing else may become a filesystem path.
_mf_valid_id() {
  printf '%s' "$1" | grep -qE '^[A-Z@#$][A-Z0-9@#$]{0,7}(\.[A-Z@#$][A-Z0-9@#$]{0,7})*(/[A-Z0-9@#$]{1,8})?$'
}

# Where a delete would actually happen: the directory of the target, with symlinks resolved.
# `rm` refuses . and .. on its own, but "../NAME" still resolves, so containment has to be
# checked rather than assumed. The final component is not resolved: deleting a symlink inside
# the mirror removes the link, not its target.
_mf_inside_mirror() { # <relative id>
  local root_real dir_real
  root_real=$(realpath -m -- "$MVS_MIRROR" 2>/dev/null) || return 1
  dir_real=$(realpath -m -- "$MVS_MIRROR/$1" 2>/dev/null) || return 1
  dir_real=$(dirname -- "$dir_real")
  case "$dir_real" in
    "$root_real"|"$root_real"/*) return 0 ;;
  esac
  return 1
}

mirror_init() { # mirror_init [root]
  [ -n "${1:-}" ] && MVS_MIRROR="$1"
  case "$MVS_MIRROR" in
    /*) ;;
    *) MVS_MIRROR="$PWD/$MVS_MIRROR" ;;
  esac
  MVS_MANIFEST="$MVS_MIRROR/.mvs-mirror.json"
  mkdir -p "$MVS_MIRROR" 2>/dev/null || { echo "cannot create $MVS_MIRROR" >&2; return 2; }
  return 0
}

mirror_rel_root() { # what to store in the manifest: relative when inside the cwd
  case "$MVS_MIRROR" in
    "$PWD"/*) printf '%s' "${MVS_MIRROR#"$PWD"/}" ;;
    *) printf '%s' "$MVS_MIRROR" ;;
  esac
}

_mf_key() { # _mf_key <json-line> <key>  -> string value
  printf '%s' "$1" | sed -n 's/.*"'"$2"'": *"\([^"]*\)".*/\1/p'
}
_mf_num() { # _mf_num <json-line> <key>  -> number value
  printf '%s' "$1" | sed -n 's/.*"'"$2"'": *\([0-9][0-9]*\).*/\1/p'
}

# Canonical text hash: CRLF/lone CR -> LF, trailing blanks dropped, trailing LF. Same value
# on the bash side, the PowerShell side and in the plugin. MVS fixed records are blank-padded
# and IND$FILE's GET drops trailing blanks, so raw-byte hashes failed two-phase verify.
_sha() {
  [ -f "$1" ] || { echo "-"; return 0; }
  if [ ! -s "$1" ]; then
    printf '\n' | sha256sum | awk '{print $1}'
    return 0
  fi
  awk '{ sub(/\r$/, ""); sub(/ +$/, ""); print }' "$1" | sha256sum | awk '{print $1}'
}

# ------------------------------------------------------------------ manifest I/O
mirror_manifest_exists() { [ -s "$MVS_MANIFEST" ]; }

# A project where nothing has been mirrored yet is not an error: an absent manifest is an
# empty mirror, and the first write creates it. (Before this, `mvs status`, `stage` and
# `backup --plan` failed in a fresh project that only had a .mvs3270.)
mirror_ensure_manifest() {
  mirror_manifest_exists && return 0
  _mf_mkdir_tmp
  : > "$MIRROR_TMP/datasets.tsv"; : > "$MIRROR_TMP/files.tsv"
  : > "$MIRROR_TMP/skipped.tsv";  : > "$MIRROR_TMP/ignored.tsv"
  : > "$MIRROR_TMP/backups.tsv";  : > "$MIRROR_TMP/plan.tsv"
  mirror_manifest_write
  _mf_cleanup_tmp
  _vlog "created an empty manifest at $MVS_MANIFEST"
  return 0
}

mirror_need_manifest() { mirror_ensure_manifest; }

# TSV: id <TAB> ds <TAB> member <TAB> kind <TAB> sha256 <TAB> bytes <TAB> synced_at
# An empty member (sequential dataset) is written as "-": a tab is IFS whitespace, so
# `read` would otherwise collapse two adjacent delimiters and shift every field.
mirror_files() {
  mirror_manifest_exists || return 0
  local line id ds mem kind sha bytes ts
  while IFS= read -r line; do
    # a file record has "ds"; a backup record (same {"id" prefix) does not
    case "$line" in *'"ds": '*'"sha256": '*) ;; *) continue ;; esac
    id=$(_mf_key "$line" id); ds=$(_mf_key "$line" ds); mem=$(_mf_key "$line" member)
    kind=$(_mf_key "$line" kind); sha=$(_mf_key "$line" sha256)
    bytes=$(_mf_num "$line" bytes); ts=$(_mf_key "$line" synced_at)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$id" "$ds" "${mem:--}" "$kind" "${sha:--}" "${bytes:-0}" "${ts:--}"
  done < "$MVS_MANIFEST"
}

# TSV: name <TAB> kind <TAB> recfm <TAB> lrecl <TAB> blksize <TAB> volser
mirror_datasets() {
  mirror_manifest_exists || return 0
  local line n k r l b v
  while IFS= read -r line; do
    case "$line" in '    {"name": '*) ;; *) continue ;; esac
    n=$(_mf_key "$line" name); k=$(_mf_key "$line" kind); r=$(_mf_key "$line" recfm)
    l=$(_mf_key "$line" lrecl); b=$(_mf_key "$line" blksize); v=$(_mf_key "$line" volser)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$k" "${r:--}" "${l:--}" "${b:--}" "${v:--}"
  done < "$MVS_MANIFEST"
}

# TSV: id <TAB> reason
mirror_skipped() {
  mirror_manifest_exists || return 0
  local line id reason
  while IFS= read -r line; do
    case "$line" in '    {"skipped": '*) ;; *) continue ;; esac
    id=$(_mf_key "$line" skipped); reason=$(_mf_key "$line" reason)
    [ -n "$reason" ] || continue
    printf '%s\t%s\n' "$id" "$reason"
  done < "$MVS_MANIFEST"
}

# TSV: id <TAB> target <TAB> when <TAB> job <TAB> ok - host-side backups this tool made.
mirror_backups() {
  mirror_manifest_exists || return 0
  local line id to at job ok
  while IFS= read -r line; do
    case "$line" in *'"to": '*'"at": '*) ;; *) continue ;; esac
    id=$(_mf_key "$line" id); to=$(_mf_key "$line" to)
    at=$(_mf_key "$line" at); job=$(_mf_key "$line" job)
    ok=true; printf '%s' "$line" | grep -q '"ok": false' && ok=false
    [ -n "$id" ] || continue
    printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$to" "$at" "$job" "$ok"
  done < "$MVS_MANIFEST"
}

# TSV: id <TAB> target <TAB> want <TAB> when <TAB> exists - the "to back up" list the panel
# keeps, so closing and reopening shows the same datasets (r saves it).
mirror_backup_plan() {
  mirror_manifest_exists || return 0
  local line id target want at exists
  while IFS= read -r line; do
    case "$line" in *'"target": '*'"want": '*) ;; *) continue ;; esac
    id=$(_mf_key "$line" id); target=$(_mf_key "$line" target)
    at=$(_mf_key "$line" at)
    want=true;  printf '%s' "$line" | grep -q '"want": false'  && want=false
    exists=false; printf '%s' "$line" | grep -q '"exists": true' && exists=true
    [ -n "$id" ] || continue
    [ -n "$at" ] || at="-"
    printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$target" "$want" "$at" "$exists"
  done < "$MVS_MANIFEST"
}

# Replace the saved plan with the given TSV file (id, target, want, at, exists).
mirror_backup_plan_save() { # <tsv>
  mirror_ensure_manifest
  _mf_mkdir_tmp
  mirror_datasets > "$MIRROR_TMP/datasets.tsv"
  mirror_files    > "$MIRROR_TMP/files.tsv"
  mirror_skipped  > "$MIRROR_TMP/skipped.tsv"
  mirror_ignored  > "$MIRROR_TMP/ignored.tsv"
  mirror_backups  > "$MIRROR_TMP/backups.tsv"
  cp "$1" "$MIRROR_TMP/plan.tsv"
  mirror_manifest_write
  _mf_cleanup_tmp
}

# Remember one backup in the manifest (id, target, job, ok). Rewrites the whole file: the
# sections it does not touch are read back first, so nothing is lost.
mirror_backup_record() { # <id> <to> <job> <ok>
  mirror_ensure_manifest
  _mf_mkdir_tmp
  mirror_datasets > "$MIRROR_TMP/datasets.tsv"
  mirror_files    > "$MIRROR_TMP/files.tsv"
  mirror_skipped  > "$MIRROR_TMP/skipped.tsv"
  mirror_ignored  > "$MIRROR_TMP/ignored.tsv"
  mirror_backups  > "$MIRROR_TMP/backups.tsv"
  mirror_backup_plan > "$MIRROR_TMP/plan.tsv"
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" "${4:-true}" \
    >> "$MIRROR_TMP/backups.tsv"
  mirror_manifest_write
  _mf_cleanup_tmp
}

# TSV: id <TAB> reason. "forgotten" datasets/members: not in the mirror, and never
# downloaded again by `export` unless the entry is removed.
mirror_ignored() {
  mirror_manifest_exists || return 0
  local line id reason
  while IFS= read -r line; do
    case "$line" in '    {"ignored": '*) ;; *) continue ;; esac
    id=$(_mf_key "$line" ignored); reason=$(_mf_key "$line" reason)
    [ -n "$id" ] || continue
    printf '%s\t%s\n' "$id" "${reason:--}"
  done < "$MVS_MANIFEST"
}

# _mirror_ignored <ds> [<member>]; true when the id (or its whole dataset) is ignored
_mirror_ignored() {
  mirror_ignored | awk -F'\t' -v d="$1" -v m="${2:-}" '
    $1 == d { f = 1 }
    m != "" && $1 == d "/" m { f = 1 }
    END { exit(f ? 0 : 1) }'
}

mirror_lookup() { # mirror_lookup <id> -> TSV record or empty
  mirror_files | awk -F'\t' -v id="$1" '$1 == id'
}

mirror_local_path() { # mirror_local_path <kind> <ds> <member>
  if [ "$1" = MEM ]; then printf '%s/%s/%s' "$MVS_MIRROR" "$2" "$3"
  else printf '%s/%s' "$MVS_MIRROR" "$2"; fi
}

mirror_manifest_write() { # from MIRROR_TMP/{datasets,files,skipped}.tsv
  local tmp="$MVS_MANIFEST.tmp.$$" now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    printf '{\n  "version": 1,\n  "root": "%s",\n  "generated": "%s",\n' \
      "$(jesc "$(mirror_rel_root)")" "$now"
    printf '  "datasets": [\n'
    local first=1 n k r l b v
    while IFS=$'\t' read -r n k r l b v; do
      [ -n "$n" ] || continue
      [ "$v" = "-" ] && v=""
      [ "$r" = "-" ] && r=""
      [ "$l" = "-" ] && l=""
      [ "$b" = "-" ] && b=""
      [ $first -eq 1 ] || printf ',\n'
      first=0
      printf '    {"name": "%s", "kind": "%s", "recfm": "%s", "lrecl": "%s", "blksize": "%s", "volser": "%s"}' \
        "$(jesc "$n")" "$(jesc "$k")" "$(jesc "$r")" "$(jesc "$l")" "$(jesc "$b")" "$(jesc "$v")"
    done < "$MIRROR_TMP/datasets.tsv"
    printf '\n  ],\n  "files": [\n'
    first=1
    local id ds mem kind sha bytes ts
    while IFS=$'\t' read -r id ds mem kind sha bytes ts; do
      [ -n "$id" ] || continue
      [ "$mem" = "-" ] && mem=""
      [ "$sha" = "-" ] && sha=""
      [ "$ts" = "-" ] && ts="$now"
      [ $first -eq 1 ] || printf ',\n'
      first=0
      printf '    {"id": "%s", "ds": "%s", "member": "%s", "kind": "%s", "sha256": "%s", "bytes": %s, "synced_at": "%s"}' \
        "$(jesc "$id")" "$(jesc "$ds")" "$(jesc "$mem")" "$(jesc "$kind")" \
        "$(jesc "$sha")" "${bytes:-0}" "$ts"
    done < "$MIRROR_TMP/files.tsv"
    printf '\n  ],\n  "skipped": [\n'
    first=1
    local reason
    while IFS=$'\t' read -r id reason; do
      [ -n "$id" ] || continue
      [ $first -eq 1 ] || printf ',\n'
      first=0
      printf '    {"skipped": "%s", "reason": "%s"}' "$(jesc "$id")" "$(jesc "$reason")"
    done < "$MIRROR_TMP/skipped.tsv"
    printf '\n  ],\n  "ignored": [\n'
    first=1
    while IFS=$'\t' read -r id reason; do
      [ -n "$id" ] || continue
      [ $first -eq 1 ] || printf ',\n'
      first=0
      printf '    {"ignored": "%s", "reason": "%s"}' "$(jesc "$id")" "$(jesc "$reason")"
    done < "$MIRROR_TMP/ignored.tsv"
    printf '\n  ],\n  "backups": [\n'
    first=1
    local to at job ok
    while IFS=$'\t' read -r id to at job ok; do
      [ -n "$id" ] || continue
      [ $first -eq 1 ] || printf ',\n'
      first=0
      printf '    {"id": "%s", "to": "%s", "at": "%s", "job": "%s", "ok": %s}' \
        "$(jesc "$id")" "$(jesc "$to")" "$at" "$job" "${ok:-true}"
    done < "$MIRROR_TMP/backups.tsv"
    printf '\n  ],\n  "backup_plan": [\n'
    first=1
    local target want existsp
    while IFS=$'\t' read -r id target want at existsp; do
      [ -n "$id" ] || continue
      [ $first -eq 1 ] || printf ',\n'
      first=0
      [ "$at" = "-" ] && at=""
      printf '    {"id": "%s", "target": "%s", "want": %s, "at": "%s", "exists": %s}' \
        "$(jesc "$id")" "$(jesc "$target")" "${want:-true}" "$at" "${existsp:-false}"
    done < "$MIRROR_TMP/plan.tsv"
    printf '\n  ]\n}\n'
  } > "$tmp" && mv "$tmp" "$MVS_MANIFEST"
  _log_add "manifest: $MVS_MANIFEST"
}

# Record a successful upload: rewrite the manifest from its own parsed content, so a
# member the manifest did not know about (a new local file) gets a record too.
mirror_manifest_touch() { # <id> <ds> <member|""> <kind> <sha256> <bytes>
  mirror_manifest_exists || return 0
  local id="$1" ds="$2" mem="$3" kind="$4" sha="$5" bytes="$6" now found=0
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _mf_mkdir_tmp
  mirror_datasets > "$MIRROR_TMP/datasets.tsv"
  mirror_skipped  > "$MIRROR_TMP/skipped.tsv"
  mirror_ignored  > "$MIRROR_TMP/ignored.tsv"
  local r_id r_ds r_mem r_kind r_sha r_bytes r_ts
  {
    [ -z "$mem" ] && mem="-"
    while IFS=$'\t' read -r r_id r_ds r_mem r_kind r_sha r_bytes r_ts; do
      [ -n "$r_id" ] || continue
      if [ "$r_id" = "$id" ]; then
        found=1
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$r_id" "$r_ds" "$r_mem" "$r_kind" "$sha" "${bytes:-0}" "$now"
      else
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$r_id" "$r_ds" "$r_mem" "$r_kind" "$r_sha" "${r_bytes:-0}" "${r_ts:--}"
      fi
    done < <(mirror_files)
    if [ "$found" = 0 ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$id" "$ds" "$mem" "$kind" "$sha" "${bytes:-0}" "$now"
    fi
  } > "$MIRROR_TMP/files.tsv"
  mirror_manifest_write
  _mf_cleanup_tmp
  _log_add "manifest: $([ "$found" = 1 ] && echo updated || echo added) $id"
  return 0
}

# ------------------------------------------------------------------ masks & selection
mask_literal_base() { # longest leading run of literal qualifiers of a mask
  local base="" rest="$1" q
  while [ -n "$rest" ]; do
    q="${rest%%.*}"
    case "$q" in *'*'*|*'%'*|*'?'*) break ;; esac
    base="${base:+$base.}$q"
    case "$rest" in *.*) rest="${rest#*.}" ;; *) rest="" ;; esac
  done
  printf '%s' "$base"
}

mask_to_re() {
  printf '%s' "$1" | sed -e 's/[.[\^$()+{}|]/\\&/g' -e 's/\*/.*/g' -e 's/%/./g' -e 's/?/./g'
}

SEL_FILE=""      # ids to include (empty = everything)
EXCL_FILE=""     # ids to leave out

_sel_load() { # _sel_load <include-list-csv> <exclude-list-csv>
  local csv
  csv="$1"; if [ -n "$csv" ]; then SEL_FILE=$(mktemp); printf '%s\n' "$csv" | tr ',' '\n' | sed '/^$/d' > "$SEL_FILE"; fi
  csv="$2"; if [ -n "$csv" ]; then EXCL_FILE=$(mktemp); printf '%s\n' "$csv" | tr ',' '\n' | sed '/^$/d' > "$EXCL_FILE"; fi
}
_sel_free() { [ -n "$SEL_FILE" ] && rm -f "$SEL_FILE"; [ -n "$EXCL_FILE" ] && rm -f "$EXCL_FILE"; SEL_FILE=""; EXCL_FILE=""; }

_selected() { # _selected <ds> <member|"">
  if [ -n "$EXCL_FILE" ]; then
    grep -qxF "$1" "$EXCL_FILE" && return 1
    [ -n "$2" ] && grep -qxF "$1/$2" "$EXCL_FILE" && return 1
  fi
  [ -z "$SEL_FILE" ] && return 0
  grep -qxF "$1" "$SEL_FILE" && return 0
  [ -n "$2" ] && grep -qxF "$1/$2" "$SEL_FILE" && return 0
  return 1
}

_mirror_is_binary() { # recfm-based: U (and VB) cannot be round-tripped as text yet
  case "$1" in U*|u*|VB*|vb*|VBS*|vbs*) return 0 ;; esac
  return 1
}

# RECFM lies often enough to matter: ISPF profile members (ISPPROF, @RPF*) are RECFM=FB
# but hold NULs and high-bit bytes, and an ASCII transfer silently mangles them - they
# then fail the two-phase verify and look like a plugin bug. Decide on the content.
_mirror_looks_binary() { # <file>; true when it is not plain text
  local f="$1" size stripped counts bad total
  [ -s "$f" ] || return 1
  size=$(wc -c < "$f")
  stripped=$(LC_ALL=C tr -d '\000' < "$f" | wc -c)
  [ "$size" -ne "$stripped" ] && return 0            # NUL bytes: certainly binary
  counts=$(LC_ALL=C awk '
    { n += length($0) + 1
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c != "\t" && (c < " " || c > "~")) bad++
      } }
    END { printf "%d %d", bad + 0, n + 0 }' "$f" 2>/dev/null)
  bad=${counts%% *}; total=${counts##* }
  [ "${total:-0}" -gt 0 ] || return 1
  [ $(( bad * 100 / total )) -gt 2 ]                  # >2% odd bytes = not text
}

# ------------------------------------------------------------------ attribute parsing
# One 'LISTDS <ds> MEMBERS' gives DCB + volumes + members, so a mirror costs one TSO
# command per dataset plus one transfer per file.
_listds_attrs() { # _listds_attrs <outputfile> -> recfm lrecl blksize dsorg volser
  local f="$1"
  local recfm lrecl blksize dsorg vol
  read -r recfm lrecl blksize dsorg <<<"$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print; exit}' "$f")"
  vol=$(awk '/--VOLUMES--/{getline; gsub(/ /,""); print; exit}' "$f")
  printf '%s %s %s %s %s' "${recfm:--}" "${lrecl:--}" "${blksize:--}" "${dsorg:--}" "${vol:--}"
}

_listds_members() { # _listds_members <outputfile>
  awk '/--MEMBERS--/{f=1;next} f' "$1" 2>/dev/null \
    | grep -E '^ *[A-Z$#@][A-Z0-9$#@]{0,7} *$' | sed -E 's/^ *//;s/ *$//'
}

_mirror_remote_exists() { # <spec>; 0 exists, 1 absent, 2 unknown
  local spec="$1" ds="$1" mem=""
  case "$spec" in *"("*")") ds="${spec%%(*}"; mem="${spec#*(}"; mem="${mem%)}" ;; esac
  if [ -n "$mem" ]; then
    mvs_tso "LISTDS '$ds' MEMBERS" >/dev/null 2>&1 || return 2
    grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56' "$MVS_OUT" && return 1
    grep -q -- '--RECFM' "$MVS_OUT" || return 2
    parse_members < "$MVS_OUT" | grep -qxF -- "$mem" && return 0
    return 1
  fi
  mvs_tso "LISTDS '$ds'" >/dev/null 2>&1 || return 2
  grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56' "$MVS_OUT" && return 1
  grep -q -- '--RECFM' "$MVS_OUT" || return 2
  return 0
}

# LRECL per dataset for this run: the manifest DCB when it knows the dataset, else one
# LISTDS. Result in MIRROR_LRECL (not a subshell call: the cache has to survive).
_MIRROR_LRECL_CACHE=""
MIRROR_LRECL=0
_mirror_lrecl() { # <ds> -> sets MIRROR_LRECL, 0 when it cannot be read
  local ds="$1" lrecl="" hit
  hit=$(printf '%s\n' "$_MIRROR_LRECL_CACHE" | awk -v d="$ds" '$1 == d { print $2; exit }')
  if [ -n "$hit" ]; then MIRROR_LRECL="$hit"; return 0; fi
  if [ -n "${MVS_MANIFEST:-}" ] && [ -f "$MVS_MANIFEST" ] && command -v mirror_datasets >/dev/null 2>&1; then
    lrecl=$(mirror_datasets | awk -F'\t' -v d="$ds" '$1 == d && $4 ~ /^[0-9]+$/ { print $4; exit }')
  fi
  if [ -z "$lrecl" ]; then
    lrecl=0
    if mvs_tso "LISTDS '$ds'" >/dev/null 2>&1; then
      if ! grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56' "$MVS_OUT" 2>/dev/null; then
        lrecl=$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print; exit}' "$MVS_OUT" | awk '{ print $2 + 0 }')
      fi
    fi
  fi
  lrecl=${lrecl:-0}
  _MIRROR_LRECL_CACHE="${_MIRROR_LRECL_CACHE}${ds} ${lrecl}"$'\n'
  MIRROR_LRECL="$lrecl"
}

# ------------------------------------------------------------------ upload one file
# Extracted from `cmd_write` so single-file writes and bulk sync share one code path.
PUT_MODE=""
PUT_SHA=""
mirror_put_one() { # <spec> <file> <expect-hash|""> <force 0|1> <two-phase 0|1>
  local spec="$1" file="$2" expect="$3" force="$4" two_phase="$5"
  if _mirror_looks_binary "$file"; then
    mvs_diag "refusing to upload $spec: $file is not a text file"
    echo "refusing to upload $spec: the local file is not text (binary members are not supported)" >&2
    return 5
  fi
  local lsha; lsha=$(_sha "$file")
  local tmp; tmp=$(mktemp)
  local has_remote=0

  # ---- conflict guard: the host copy must still be what we downloaded -----------
  # A brand-new local file has no expected hash. Check the catalog first: a receive-transfer
  # for a member that does not exist waits for the host until the transfer timeout.
  local probe_remote=1
  if [ -z "$expect" ] || [ "$expect" = "-" ]; then
    _mirror_remote_exists "$spec"
    local erc=$?
    [ "$erc" = 1 ] && probe_remote=0
  fi
  if [ "$probe_remote" = 1 ] && xfer_get "$(norm_ds "$spec")" "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
    if _mirror_looks_binary "$tmp"; then
      rm -f "$tmp"
      mvs_diag "refusing to overwrite $spec: the host copy is not text"
      echo "refusing to overwrite $spec: the host copy is not a text member" >&2
      return 5
    fi
    has_remote=1
    local rsha; rsha=$(_sha "$tmp")
    _log_add "remote hash $spec: $rsha"
    if [ -n "$expect" ] && [ "$expect" != "-" ] && [ "$expect" != "$rsha" ] && [ "$force" = 0 ]; then
      rm -f "$tmp"
      mvs_diag "conflict on $spec: remote changed since download"
      if [ "$JSON" = 1 ]; then
        printf '{"error":"conflict","name":"%s","expected":"%s","actual":"%s"}\n' \
          "$(jesc "$spec")" "$(jesc "$expect")" "$rsha"
      else
        printf 'conflict: %s changed on the host\n  expected %s\n  actual   %s\n  re-read it, or force with --force\n' \
          "$spec" "$expect" "$rsha" >&2
      fi
      return 6
    fi
    # ---- backup before overwriting ---------------------------------------------
    local bdir="$MVS_CACHE/backups/$MVS_HOST/$MVS_USER"
    mkdir -p "$bdir" 2>/dev/null
    local bname bfile
    bname=$(printf '%s' "$spec" | tr '()' '__')
    bfile="$bdir/${bname}.$(date -u +%Y%m%dT%H%M%SZ).${rsha:0:12}"
    cp "$tmp" "$bfile" 2>/dev/null && _log_add "backup: $bfile"
  elif [ -n "$expect" ] && [ "$expect" != "-" ] && [ "$force" = 0 ]; then
    rm -f "$tmp"
    mvs_diag "member $spec does not exist on the host, but a hash was expected"
    echo "conflict: $spec does not exist on the host (nothing to overwrite)" >&2
    return 6
  fi
  rm -f "$tmp"

  # ---- two-phase: temp member -> verify -> rotate target to backup -> rename -----
  # TSO RENAME refuses to overwrite ("MEMBER x ALREADY EXISTS"), so an existing member
  # is first rotated to a backup member, then the verified upload is renamed in.
  local ds="${spec%%(*}"
  if [ "$two_phase" = 1 ] && [ "$ds" != "$spec" ]; then
    _mirror_lrecl "$ds"
    local lrecl="${MIRROR_LRECL:-0}"
    if [ "$lrecl" -gt 0 ] 2>/dev/null; then
      local badline
      badline=$(awk -v n="$lrecl" '{ sub(/\r$/, ""); if (length($0) > n) { print NR ":" length($0); exit } }' "$file")
      if [ -n "$badline" ]; then
        local bl="${badline%%:*}" ll="${badline##*:}"
        mvs_diag "upload skipped for $spec: line $bl is $ll characters, dataset LRECL is $lrecl"
        echo "$spec: skipped - line $bl is $ll characters, dataset LRECL is $lrecl; MVS would truncate it" >&2
        return 5
      fi
    fi
    PUT_MODE="two-phase"
    local nanosec tmpmem bakmem target back ok
    nanosec=$(date +%N)
    tmpmem="M$(printf '%s' "$nanosec" | cut -c1-6)"
    bakmem="B$(printf '%s' "$nanosec" | cut -c7-12)"
    target="$ds($tmpmem)"
    _log_add "two-phase: uploading to $target"

    if ! xfer_put "$(norm_ds "$target")" "$file"; then
      mvs_diag "upload failed for $target: ${MVS_LAST_ERROR:-unknown}"
      echo "transfer failed: ${MVS_LAST_ERROR:-unknown}" >&2
      return 5
    fi

    back=$(mktemp); ok=1
    if xfer_get "$(norm_ds "$target")" "$back" 2>/dev/null && [ -s "$back" ]; then
      [ "$(_sha "$back")" = "$lsha" ] || ok=0
    else
      ok=0
    fi
    rm -f "$back"
    if [ "$ok" = 0 ]; then
      mvs_tso "DELETE '$target'" >/dev/null 2>&1
      mvs_diag "two-phase verify failed for $target (content mismatch after upload)"
      echo "two-phase write failed: uploaded copy does not match $file" >&2
      return 5
    fi

    if [ "$has_remote" = 1 ]; then
      if ! mvs_tso_ok "RENAME '$spec' '$ds($bakmem)'"; then
        mvs_tso "DELETE '$target'" >/dev/null 2>&1
        mvs_diag "two-phase: cannot rotate $spec to $ds($bakmem): ${MVS_LAST_ERROR:-unknown}"
        echo "two-phase write failed: cannot create backup member (${MVS_LAST_ERROR:-unknown})" >&2
        return 5
      fi
      _log_add "rotated $spec -> $ds($bakmem)"
    fi

    if ! mvs_tso_ok "RENAME '$target' '$spec'"; then
      mvs_diag "two-phase: RENAME $target -> $spec failed: ${MVS_LAST_ERROR:-unknown}"
      if [ "$has_remote" = 1 ]; then
        mvs_tso_ok "RENAME '$ds($bakmem)' '$spec'" \
          && _log_add "rolled back $ds($bakmem) -> $spec" \
          || _log_add "ROLLBACK FAILED: backup member is $ds($bakmem)"
      fi
      mvs_tso "DELETE '$target'" >/dev/null 2>&1
      echo "two-phase write failed: rename failed (${MVS_LAST_ERROR:-unknown})" >&2
      return 5
    fi
    _log_add "renamed $target -> $spec"
    [ "$has_remote" = 1 ] && { mvs_tso "DELETE '$ds($bakmem)'" >/dev/null 2>&1 && _log_add "removed backup $ds($bakmem)"; }
  else
    PUT_MODE="direct"
    if ! xfer_put "$(norm_ds "$spec")" "$file"; then
      mvs_diag "upload failed for $spec: ${MVS_LAST_ERROR:-unknown}"
      echo "transfer failed: ${MVS_LAST_ERROR:-unknown}" >&2
      return 5
    fi
  fi
  PUT_SHA="$lsha"
  return 0
}

# ------------------------------------------------------------------ which
# Map a local file to an MVS name. Used by the plugin's "save = upload" hook so it does
# not re-implement the layout rules. Kept as variables + a thin printer: cmd_put used to
# parse cmd_which's own output, and under --json the "id" it got back was a JSON blob,
# which surfaced as 'Transfer ... Syntax error: ")" or "," expected at column 41'.
WHICH_ID=""; WHICH_DS=""; WHICH_MEMBER=""; WHICH_KIND=""; WHICH_TRACKED=true; WHICH_ERR=""

which_resolve() { # which_resolve <path>; sets WHICH_* (returns 2 or 3 on failure)
  local path="$1" abs dir rel rec
  which_clear
  dir=$(cd "$(dirname "$path")" 2>/dev/null && pwd) || { WHICH_ERR="no such file: $path"; return 2; }
  abs="$dir/$(basename "$path")"
  case "$abs" in
    "$MVS_MIRROR"/*) ;;
    *) WHICH_ERR="$path is outside the mirror ($MVS_MIRROR)"; return 2 ;;
  esac
  rel="${abs#"$MVS_MIRROR"/}"
  rec=$(mirror_lookup "$rel")
  if [ -n "$rec" ]; then
    WHICH_ID=$(printf '%s' "$rec" | cut -f1)
    WHICH_DS=$(printf '%s' "$rec" | cut -f2)
    WHICH_MEMBER=$(printf '%s' "$rec" | cut -f3)
    WHICH_KIND=$(printf '%s' "$rec" | cut -f4)
    [ "$WHICH_MEMBER" = "-" ] && WHICH_MEMBER=""
    case "$WHICH_KIND" in PS|MEM) ;; *) WHICH_KIND=MEM ;; esac
    WHICH_TRACKED=true
    return 0
  fi
  case "$rel" in
    */*) WHICH_DS="${rel%/*}"; WHICH_MEMBER="${rel##*/}"; WHICH_KIND=MEM ;;
    *) WHICH_ERR="$path is not part of the mirror manifest"; return 3 ;;
  esac
  if ! mirror_datasets | awk -F'\t' -v d="$WHICH_DS" '$1==d && $2=="PO"{f=1} END{exit(f?0:1)}'; then
    WHICH_ERR="dataset $WHICH_DS is not in the mirror manifest"
    return 3
  fi
  WHICH_ID="$WHICH_DS/$WHICH_MEMBER"
  WHICH_TRACKED=false
  return 0
}

which_clear() { WHICH_ID=""; WHICH_DS=""; WHICH_MEMBER=""; WHICH_KIND=""; WHICH_TRACKED=true; WHICH_ERR=""; WHICH_SHA=""; }

cmd_which() {
  local path="" to=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --to) to="$2"; shift ;;
      --to=*) to="${1#*=}" ;;
      -*) echo "which: unknown option $1" >&2; exit 2 ;;
      *) path="$1" ;;
    esac
    shift
  done
  if [ -n "$to" ]; then mirror_init "$to" || exit 2; else mirror_init || exit 2; fi
  mirror_need_manifest
  which_resolve "$path" || { echo "which: ${WHICH_ERR:-cannot resolve $path}" >&2; exit 3; }
  if [ "$JSON" = 1 ]; then
    # the sha the manifest recorded for it: the guard for a put, and what "already in sync" means
    WHICH_SHA=$(mirror_lookup "$WHICH_ID" 2>/dev/null | cut -f5)
    [ "$WHICH_SHA" = "-" ] && WHICH_SHA=""
    printf '{"id":"%s","ds":"%s","member":"%s","kind":"%s","tracked":%s,"sha":"%s"}\n' \
      "$(jesc "$WHICH_ID")" "$(jesc "$WHICH_DS")" "$(jesc "$WHICH_MEMBER")" \
      "$WHICH_KIND" "$WHICH_TRACKED" "$(jesc "$WHICH_SHA")"
  else
    printf '%s  %s\n' "$WHICH_ID" "$([ "$WHICH_TRACKED" = true ] && echo tracked || echo new)"
  fi
}

cmd_export() {
  local mask="" include="" exclude="" force=0 root="" listing=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --select) include="$2"; shift ;;
      --select=*) include="${1#*=}" ;;
      --exclude) exclude="$2"; shift ;;
      --exclude=*) exclude="${1#*=}" ;;
      --to) root="$2"; shift ;;
      --to=*) root="${1#*=}" ;;
      --force) force=1 ;;
      --list) listing=1 ;;
      -*) echo "export: unknown option $1" >&2; exit 2 ;;
      *) [ -z "$mask" ] && mask="$1" || { echo "export: extra argument $1" >&2; exit 2; } ;;
    esac
    shift
  done
  if [ -n "$root" ]; then mirror_init "$root" || exit 2; else mirror_init || exit 2; fi
  mask=$(printf '%s' "${mask:-${MVS_MASK:-$MVS_USER}}" | tr 'a-z' 'A-Z')

  need_pass
  local base; base=$(mask_literal_base "$mask")
  if [ -z "$base" ]; then
    echo "export: the mask must start with a literal qualifier (e.g. HERC01.*.JCL)" >&2
    exit 2
  fi

  mvs_login || exit $?
  _mf_mkdir_tmp
  # an export rewrites the manifest: carry the "forgotten" list over, or the next
  # export would silently bring back everything the user just removed
  [ -s "$MVS_MANIFEST" ] && mirror_ignored > "$MIRROR_TMP/ignored.tsv"
  _sel_load "$include" "$exclude"

  local names
  if [ -n "$include" ]; then
    # The client already picked: every id says which dataset to visit, so there is no
    # reason to walk the whole mask (that was ten LISTDS for a one-member download).
    names=$(printf '%s\n' "$include" | tr ',' '\n' | sed -e 's#/.*$##' -e '/^$/d' | sort -u)
    _vlog "selection -> $(printf '%s' "$names" | tr '\n' ' ')"
  elif printf '%s' "$mask" | grep -qE '[*%?]'; then
    mvs_tso "LISTC LEVEL('$base')" || exit $?
    names=$(parse_dsnames < "$MVS_OUT" | grep -E "^$(mask_to_re "$mask")\$")
  else
    # an exact name: "LISTC LEVEL('A.B.C')" lists what is *below* A.B.C and never A.B.C
    # itself, so the name is taken as given and LISTDS (below) decides if it exists.
    names="$mask"
  fi

  if [ "$listing" = 1 ]; then
    # detail in the SAME session: kind/recfm/members are what a picker needs, and one
    # TSO command per dataset is cheap compared with a second logon
    local n recfm lrecl blk dsorg vol kind members first=1
    [ "$JSON" = 1 ] && printf '{"mask":"%s","datasets":[' "$(jesc "$mask")"
    while IFS= read -r n; do
      [ -n "$n" ] || continue
      _selected "$n" "" || continue
      _mirror_ignored "$n" "" && { _log "skip $n (forgotten)"; continue; }
      if ! mvs_tso "LISTDS '$n' MEMBERS"; then
        [ "$mask" = "$n" ] && echo "export: no dataset named $n" >&2
        continue
      fi
      if grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56707I' "$MVS_OUT"; then
        [ "$mask" = "$n" ] && echo "export: no dataset named $n" >&2
        continue
      fi
      read -r recfm lrecl blk dsorg vol <<<"$(_listds_attrs "$MVS_OUT")"
      case "$dsorg" in *PO*) kind=PO ;; *) kind=PS ;; esac
      members=""
      [ "$kind" = PO ] && members=$(_listds_members "$MVS_OUT")
      if [ "$JSON" = 1 ]; then
        [ $first -eq 1 ] || printf ','
        first=0
        printf '{"name":"%s","kind":"%s","recfm":"%s","skipped":%s,"members":[' \
          "$(jesc "$n")" "$kind" "$(jesc "$recfm")" \
          "$(_mirror_is_binary "$recfm" && echo true || echo false)"
        local mf=1 m
        while IFS= read -r m; do
          [ -n "$m" ] || continue
          _selected "$n" "$m" || continue
          _mirror_ignored "$n" "$m" && continue
          [ $mf -eq 1 ] || printf ','; mf=0
          printf '"%s"' "$(jesc "$m")"
        done <<<"$members"
        printf ']}'
      else
        if [ "$kind" = PO ]; then
          printf '%-44s PO  %-3s %s member(s)\n' "$n" "$recfm" "$(printf '%s' "$members" | grep -c . )"
        else
          printf '%-44s PS  %-3s\n' "$n" "$recfm"
        fi
      fi
    done <<<"$names"
    [ "$JSON" = 1 ] && printf ']}\n'
    _sel_free; _mf_cleanup_tmp
    exit 0
  fi

  MVS_MAX_XFER_FAILS=${MVS_MAX_XFER_FAILS:-3}
  local got=0 skipped=0 failed=0 same=0 consec=0 drops=0 n attrs recfm lrecl blk dsorg vol kind members m id local tmp sha
  local rc=0
  local total_n; total_n=$(printf '%s\n' "$names" | grep -c . || true)
  local done_n=0
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    done_n=$((done_n + 1))
    _progress dataset "$done_n/$total_n $n"
    if _cancel_requested; then
      _progress cancel "stopped after $((done_n - 1))/$total_n dataset(s)"
      failed=$((failed+1)); rc=130; break
    fi
    if ! mvs_tso "LISTDS '$n' MEMBERS" || grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56707I' "$MVS_OUT"; then
      if [ "$mask" = "$n" ] || [ -n "$include" ]; then echo "export: no dataset named $n" >&2; fi
      failed=$((failed+1)); rc=7; continue
    fi
    read -r recfm lrecl blk dsorg vol <<<"$(_listds_attrs "$MVS_OUT")"
    case "$dsorg" in *PO*) kind=PO ;; *) kind=PS ;; esac
    members=""
    [ "$kind" = PO ] && members=$(_listds_members "$MVS_OUT")
    local mtotal=1 mdone=0
    [ "$kind" = PO ] && mtotal=$(printf '%s\n' "$members" | grep -c . || true)

    # a dataset that is not selected and has no selected member is skipped entirely
    if _mirror_ignored "$n" ""; then
      _log "skip $n (forgotten: in the ignored list)"
      continue
    fi

    local any=0
    if _selected "$n" ""; then any=1; fi
    if [ "$any" = 0 ] && [ -n "$members" ]; then
      while IFS= read -r m; do
        [ -n "$m" ] && _selected "$n" "$m" && { any=1; break; }
      done <<<"$members"
    fi
    if [ "$any" = 0 ]; then
      _log "skip $n (nothing selected)"
      continue
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$kind" "$recfm" "$lrecl" "$blk" "$vol" >> "$MIRROR_TMP/datasets.tsv"

    if _mirror_is_binary "$recfm"; then
      printf '%s\t%s\n' "$n" "recfm=$recfm (not text)" >> "$MIRROR_TMP/skipped.tsv"
      skipped=$((skipped+1)); _log "skip $n: RECFM=$recfm"
      continue
    fi

    if [ "$kind" = PO ]; then
      mkdir -p "$MVS_MIRROR/$n" 2>/dev/null
      if [ -z "$members" ]; then _log "note: $n has no members"; fi
      while IFS= read -r m; do
        [ -n "$m" ] || continue
        _selected "$n" "$m" || continue
        if _mirror_ignored "$n" "$m"; then _log "skip $n/$m (forgotten)"; continue; fi
        id="$n/$m"
        local="$MVS_MIRROR/$id"
        tmp=$(mktemp)
        _progress file "$((mdone + 1))/$mtotal $id"
        # An empty member is a legitimate member: s3270 tells us whether the transfer
        # itself failed, so judge by that, not by the file size.
        if ! xfer_get "$n($m)" "$tmp"; then
          rm -f "$tmp"
          local why="${MVS_LAST_ERROR:-transfer failed}"
          if _mvs_connection_lost "$why"; then
            # the host dropped the session: that member cannot be fetched, but the rest can
            _progress fail "$id: the host dropped the connection while sending it - skipped"
            printf '%s\t%s\n' "$id" "the host dropped the connection while sending this member" >> "$MIRROR_TMP/skipped.tsv"
            failed=$((failed+1)); rc=7; consec=0; drops=$((drops+1))
            _log "connection dropped while fetching $id ($why); reconnecting"
            _progress note "reconnecting after the connection was dropped"
            if ! mvs_session_restart; then
              _progress fail "stopping: could not reconnect"
              _log "reconnect failed after $id"
              break
            fi
            [ "$drops" -ge 3 ] && { _progress fail "stopping: the connection was dropped 3 times"; break; }
            continue
          fi
          _progress fail "$id: $why"
          printf '%s\t%s\n' "$id" "transfer failed: $(printf '%s' "$why" | tr '\r\n' '  ' | cut -c1-120)" >> "$MIRROR_TMP/skipped.tsv"
          failed=$((failed+1)); consec=$((consec+1)); rc=7; _log "failed $id ($why)"
          if [ "$consec" -ge "$MVS_MAX_XFER_FAILS" ]; then
            _progress fail "stopping: $consec transfers failed in a row - the session looks stuck"
            _log "stopping after $consec consecutive transfer failures"
            break
          fi
          continue
        fi
        consec=0
        if [ ! -s "$tmp" ]; then
          _log "note: $id is empty on the host"
        fi
        if _mirror_looks_binary "$tmp"; then
          rm -f "$tmp"
          printf '%s\t%s\n' "$id" "binary content (not a text member)" >> "$MIRROR_TMP/skipped.tsv"
          skipped=$((skipped+1)); _log "skip $id: binary content"
          continue
        fi
        mdone=$((mdone + 1))
        sha=$(_sha "$tmp")
        if [ -f "$local" ] && [ "$(_sha "$local")" = "$sha" ] && [ "$force" = 0 ]; then
          rm -f "$tmp"; same=$((same+1)); _log "same $id"
        else
          if [ -f "$local" ]; then
            local bdir="$MVS_CACHE/backups/local"
            mkdir -p "$bdir" 2>/dev/null
            cp "$local" "$bdir/$(printf '%s' "$id" | tr '/' '_').$(date -u +%Y%m%dT%H%M%SZ)" 2>/dev/null
          fi
          mv "$tmp" "$local" && got=$((got+1)) && _log "got $id"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$n" "$m" MEM "$sha" "$(wc -c <"$local")" >> "$MIRROR_TMP/files.tsv"
      done <<<"$members"
    else
      id="$n"; local="$MVS_MIRROR/$n"
      _selected "$n" "" || { _log "skip $id (not selected)"; continue; }
      tmp=$(mktemp)
      _progress file "1/1 $id"
      if ! xfer_get "$n" "$tmp"; then
        rm -f "$tmp"
        local why="${MVS_LAST_ERROR:-transfer failed}"
        if _mvs_connection_lost "$why"; then
          _progress fail "$id: the host dropped the connection while sending it - skipped"
          printf '%s\t%s\n' "$id" "the host dropped the connection while sending this dataset" >> "$MIRROR_TMP/skipped.tsv"
          _log "connection dropped while fetching $id ($why); reconnecting"
          if ! mvs_session_restart; then _progress fail "stopping: could not reconnect"; break; fi
          failed=$((failed+1)); rc=7; continue
        fi
        _progress fail "$id: $why"
        printf '%s\t%s\n' "$id" "transfer failed: $(printf '%s' "$why" | tr '\r\n' '  ' | cut -c1-120)" >> "$MIRROR_TMP/skipped.tsv"
        failed=$((failed+1)); rc=7; _log "failed $id ($why)"
        continue
      fi
      if [ ! -s "$tmp" ]; then
        _log "note: $id is empty on the host"
      fi
      if _mirror_looks_binary "$tmp"; then
        rm -f "$tmp"
        printf '%s\t%s\n' "$id" "binary content (not a text dataset)" >> "$MIRROR_TMP/skipped.tsv"
        skipped=$((skipped+1)); _log "skip $id: binary content"
        continue
      fi
      sha=$(_sha "$tmp")
      if [ -f "$local" ] && [ "$(_sha "$local")" = "$sha" ] && [ "$force" = 0 ]; then
        rm -f "$tmp"; same=$((same+1)); _log "same $id"
      else
        if [ -f "$local" ]; then
          local bdir="$MVS_CACHE/backups/local"
          mkdir -p "$bdir" 2>/dev/null
          cp "$local" "$bdir/$(printf '%s' "$id").$(date -u +%Y%m%dT%H%M%SZ)" 2>/dev/null
        fi
        mv "$tmp" "$local" && got=$((got+1)) && _log "got $id"
      fi
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$n" "-" PS "$sha" "$(wc -c <"$local")" >> "$MIRROR_TMP/files.tsv"
    fi
  done <<<"$names"

  # Nothing this run did not visit may vanish from the manifest, and a failed transfer must not
  # throw away the record of a copy we already have (that made `status` call good files failed,
  # and made the next export download everything again).
  _export_merge
  mirror_manifest_write
  _sel_free; _mf_cleanup_tmp

  if [ "$JSON" = 1 ]; then
    printf '{"mask":"%s","root":"%s","got":%s,"same":%s,"skipped":%s,"failed":%s,"manifest":"%s"}\n' \
      "$(jesc "$mask")" "$(jesc "$(mirror_rel_root)")" "$got" "$same" "$skipped" "$failed" \
      "$(jesc "$MVS_MANIFEST")"
  else
    printf '%s: %s downloaded, %s unchanged, %s skipped, %s failed\n' \
      "$(mirror_rel_root)" "$got" "$same" "$skipped" "$failed"
    [ "$failed" -gt 0 ] && echo "see '$PROG log' for details" >&2
  fi
  exit "$rc"
}

# ------------------------------------------------------------------ put (single file)
# "Save this file and it goes back": resolve the path through the manifest, upload with
# the recorded hash as the conflict guard, then update the manifest.
cmd_put() {
  local path="" force=0 dry=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1 ;;
      --dry-run|-n) dry=1 ;;
      --to) MVS_MIRROR="$2"; shift ;;
      -*) echo "put: unknown option $1" >&2; exit 2 ;;
      *) path="$1" ;;
    esac
    shift
  done
  [ -n "$path" ] || { echo "usage: put <local file>" >&2; exit 2; }
  [ -f "$path" ] || { echo "put: no such file $path" >&2; exit 2; }
  mirror_init || exit 2
  mirror_need_manifest

  which_resolve "$path" || { echo "put: ${WHICH_ERR:-$path is not part of the mirror}" >&2; exit 3; }
  local id="$WHICH_ID" kind="$WHICH_KIND" ds="$WHICH_DS" member="$WHICH_MEMBER" sha
  sha=$(mirror_lookup "$id" | cut -f5)
  [ -n "$sha" ] && [ "$sha" = "-" ] && sha=""

  if [ "$dry" = 1 ]; then
    printf 'would put %s (%s, expect %s)\n' "$id" "$kind" "${sha:-none}"
    return 0
  fi

  need_pass
  mvs_login || exit $?
  local two=0; [ "$kind" = MEM ] && two=1
  local spec="$id"; [ "$kind" = MEM ] && spec="$ds($member)"
  mirror_put_one "$spec" "$path" "$sha" "$force" "$two" || exit $?
  mirror_manifest_touch "$id" "$ds" "$member" "$kind" "$PUT_SHA" "$(wc -c <"$path")"
  if [ "$JSON" = 1 ]; then
    printf '{"put":"%s","from":"%s","bytes":%s,"sha256":"%s","mode":"%s"}\n' \
      "$(jesc "$id")" "$(jesc "$path")" "$(wc -c <"$path")" "$PUT_SHA" "$PUT_MODE"
  else
    echo "put $id ($(wc -c <"$path") bytes, $PUT_MODE)"
  fi
}

# A partial export (--select/--exclude) must not rewrite the manifest with only what it
# visited: everything else keeps its records. Without this, picking one member made the
# other mirrored files look untracked (and therefore "new" to upload).
_export_merge() {
  # 1. rescue: a transfer that failed for a member we already have is not a reason to forget it
  local got_ids="$MIRROR_TMP/got-ids.tsv" id reason prev_path
  awk -F'\t' '{ print $1 }' "$MIRROR_TMP/files.tsv" | sort -u > "$got_ids"
  if [ -s "$MIRROR_TMP/skipped.tsv" ]; then
    local keep_ids="$MIRROR_TMP/keep-ids.tsv" rescued=0
    : > "$keep_ids"
    while IFS=$'\t' read -r id reason; do
      [ -n "$id" ] || continue
      case "$reason" in 'transfer failed'*) ;; *) continue ;; esac
      grep -qxF -- "$id" "$got_ids" && continue
      prev_path=$(mirror_lookup "$id" | { IFS=$'\t' read -r _id ds mem kind sha bytes ts; mirror_local_path "$kind" "$ds" "$mem"; })
      [ -n "$prev_path" ] && [ -f "$prev_path" ] || continue
      mirror_lookup "$id" >> "$MIRROR_TMP/files.tsv"
      printf '%s\n' "$id" >> "$keep_ids"
      _progress note "$id: keeping the copy we already have (the transfer failed)"
      rescued=$((rescued+1))
    done < "$MIRROR_TMP/skipped.tsv"
    if [ "$rescued" -gt 0 ]; then
      grep -vF -f "$keep_ids" "$MIRROR_TMP/skipped.tsv" > "$MIRROR_TMP/skipped.new" || :
      mv "$MIRROR_TMP/skipped.new" "$MIRROR_TMP/skipped.tsv"
      failed=$((failed > rescued ? failed - rescued : 0))
    fi
  fi

  # 2. keep every previous record this run did not touch, matched by id: an unselected member
  # of a visited dataset must survive, and so must the datasets that were not visited at all.
  local new_ids="$MIRROR_TMP/new-ids.tsv"
  { awk -F'\t' '{ print $1 }' "$MIRROR_TMP/files.tsv"
    awk -F'\t' '{ print $1 }' "$MIRROR_TMP/skipped.tsv"; } | sort -u > "$new_ids"
  local n k r l b v ds mem kind sha bytes ts
  mirror_datasets | while IFS=$'\t' read -r n k r l b v; do
    [ -n "$n" ] || continue
    cut -f1 "$MIRROR_TMP/datasets.tsv" | grep -qxF -- "$n" && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$k" "$r" "$l" "$b" "$v"
  done >> "$MIRROR_TMP/datasets.tsv"
  mirror_files | while IFS=$'\t' read -r id ds mem kind sha bytes ts; do
    [ -n "$id" ] || continue
    grep -qxF -- "$id" "$new_ids" && continue
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$ds" "$mem" "$kind" "$sha" "${bytes:-0}" "$ts"
  done >> "$MIRROR_TMP/files.tsv"
  mirror_skipped | while IFS=$'\t' read -r id reason; do
    [ -n "$id" ] || continue
    grep -qxF -- "$id" "$new_ids" && continue
    printf '%s\t%s\n' "$id" "$reason"
  done >> "$MIRROR_TMP/skipped.tsv"
}

# ------------------------------------------------------------------ forget
# Drop something from the mirror and, by default, remember that decision: the id goes into
# the manifest's "ignored" list so a later `export` (same mask) does not bring it back.
# Nothing is ever deleted on the host - this is a local decision only.
cmd_forget() {
  local keep=0 ignore=1 dry=0
  local -a args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --keep-local) keep=1 ;;
      --no-ignore) ignore=0 ;;
      --dry-run|-n) dry=1 ;;
      --to) MVS_MIRROR="$2"; shift ;;
      -*) echo "forget: unknown option $1" >&2; exit 2 ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  [ ${#args[@]} -gt 0 ] || { echo "usage: forget <id|path>... [--keep-local] [--no-ignore]" >&2; exit 2; }
  mirror_init || exit 2
  mirror_need_manifest

  # resolve every argument to a dataset or DS/MEMBER id (paths allowed)
  local forget_list; forget_list=$(mktemp)
  local a raw ds mem kind
  for a in "${args[@]}"; do
    raw=""
    if [ -e "$a" ]; then
      which_resolve "$a" && raw="$WHICH_ID" || raw=""
    fi
    if [ -z "$raw" ]; then
      raw=$(printf '%s' "$a" | tr 'a-z' 'A-Z' | sed 's/^ *//;s/ *$//')
      case "$raw" in
        *\(*")") raw="$(printf '%s' "${raw%%(*}")/$(printf '%s' "${raw#*(}" | sed 's/)$//')" ;;
        */*) ;;
        *) ;;  # a plain dataset name
      esac
    fi
    [ -n "$raw" ] || { echo "forget: cannot resolve $a" >&2; rm -f "$forget_list"; exit 3; }
    if ! _mf_valid_id "$raw"; then
      echo "forget: '$a' is not a dataset or member of the mirror" >&2
      rm -f "$forget_list"
      exit 2
    fi
    if [ ! -f "$MVS_MIRROR/$raw" ] && [ ! -d "$MVS_MIRROR/$raw" ] && [ -e "$MVS_MIRROR/$raw" ]; then
      echo "forget: '$a' is outside the mirror" >&2
      rm -f "$forget_list"
      exit 2
    fi
    if ! _mf_inside_mirror "$raw"; then
      echo "forget: refusing to touch '$a' - it resolves outside $MVS_MIRROR" >&2
      rm -f "$forget_list"
      exit 2
    fi
    printf '%s\n' "$raw" >> "$forget_list"
  done

  local reason="forgotten"; [ "$keep" = 1 ] && reason="forgotten (local copy kept)"
  _mf_mkdir_tmp
  mirror_skipped > "$MIRROR_TMP/skipped.tsv"
  mirror_ignored > "$MIRROR_TMP/ignored.tsv"

  # datasets: keep the ones not mentioned
  mirror_datasets | while IFS=$'\t' read -r n k r l b v; do
    if grep -qxF "$n" "$forget_list"; then continue; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$k" "$r" "$l" "$b" "$v"
  done > "$MIRROR_TMP/datasets.tsv"

  # files: drop those whose dataset or exact id was forgotten
  mirror_files | while IFS=$'\t' read -r id ds mem k sha bytes ts; do
    if grep -qxF "$ds" "$forget_list" || grep -qxF "$id" "$forget_list"; then continue; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$ds" "$mem" "$k" "$sha" "${bytes:-0}" "$ts"
  done > "$MIRROR_TMP/files.tsv"

  if [ "$ignore" = 1 ]; then
    local id
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      grep -qF "$(printf '%s\t' "$id")" "$MIRROR_TMP/ignored.tsv" 2>/dev/null \
        || printf '%s\t%s\n' "$id" "$reason" >> "$MIRROR_TMP/ignored.tsv"
    done < "$forget_list"
  fi

  # local files
  local removed=0
  if [ "$keep" = 0 ] && [ "$dry" = 0 ]; then
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      case "$id" in
        */*) if [ -f "$MVS_MIRROR/$id" ]; then rm -f "$MVS_MIRROR/$id"; removed=$((removed+1)); fi ;;
        *) if [ -d "$MVS_MIRROR/$id" ]; then rm -rf "${MVS_MIRROR:?}/$id"; removed=$((removed+1));
           elif [ -f "$MVS_MIRROR/$id" ]; then rm -f "$MVS_MIRROR/$id"; removed=$((removed+1)); fi ;;
      esac
    done < "$forget_list"
  fi

  if [ "$dry" = 1 ]; then
    while IFS= read -r id; do printf 'would forget %s\n' "$id"; done < "$forget_list"
    rm -f "$forget_list"; _mf_cleanup_tmp
    return 0
  fi

  mirror_manifest_write
  _mf_cleanup_tmp
  local n_counts; n_counts=$(grep -c . "$forget_list")
  rm -f "$forget_list"

  if [ "$JSON" = 1 ]; then
    printf '{"forgotten":%s,"removed":%s,"ignored":%s}\n' \
      "$n_counts" "$removed" "$([ "$ignore" = 1 ] && echo true || echo false)"
  else
    printf 'forgot %s item(s), removed %s local file(s)' "$n_counts" "$removed"
    [ "$ignore" = 1 ] && printf ', now ignored by export' 
    printf '\n'
    [ "$keep" = 1 ] && echo "note: the local copies are still there - :MvsSync would treat a kept member as a new file" >&2
  fi
  return 0
}

# ------------------------------------------------------------------ status
cmd_status() {
  local remote=0 include="" exclude=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --remote) remote=1 ;;
      --select) include="$2"; shift ;;
      --select=*) include="${1#*=}" ;;
      --exclude) exclude="$2"; shift ;;
      --exclude=*) exclude="${1#*=}" ;;
      --to) MVS_MIRROR="$2"; shift ;;
      -*) echo "status: unknown option $1" >&2; exit 2 ;;
    esac
    shift
  done
  mirror_init || exit 2
  mirror_need_manifest
  _sel_load "$include" "$exclude"

  local id ds mem kind sha bytes local lsha state n_clean=0 n_mod=0 n_missing=0 n_new=0 lines=""
  while IFS=$'\t' read -r id ds mem kind sha bytes _ts; do
    [ -n "$id" ] || continue
    [ "$mem" = "-" ] && mem=""
    [ "$sha" = "-" ] && sha=""
    _selected "$ds" "$mem" || continue
    local=$(mirror_local_path "$kind" "$ds" "$mem")
    if [ ! -f "$local" ]; then
      state="missing"; n_missing=$((n_missing+1))
    else
      lsha=$(_sha "$local")
      if [ "$lsha" = "$sha" ]; then state="clean"; n_clean=$((n_clean+1))
      else state="modified"; n_mod=$((n_mod+1)); fi
    fi
    if [ "$remote" = 1 ] && [ "$state" != "clean" ]; then
      : # remote comparison happens only when asked explicitly, see sync --remote
    fi
    lines+="$state"$'\t'"$id"$'\t'"$local"$'\n'
  done < <(mirror_files)

  # untracked files inside mirrored PDS folders = new members
  local d f rel
  while IFS=$'\t' read -r n kind _ _ _ _; do
    [ -n "$n" ] || continue
    [ "$kind" = PO ] || continue
    [ -d "$MVS_MIRROR/$n" ] || continue
    for f in "$MVS_MIRROR/$n"/*; do
      [ -f "$f" ] || continue
      rel="$n/${f##*/}"
      mirror_lookup "$rel" | grep -q . && continue
      _selected "$n" "${f##*/}" || continue
      lines+="new"$'\t'"$rel"$'\t'"$f"$'\n'
      n_new=$((n_new+1))
    done
  done < <(mirror_datasets)

  _sel_free

  if [ "$JSON" = 1 ]; then
    printf '{"clean":%s,"modified":%s,"missing":%s,"new":%s,"files":[' \
      "$n_clean" "$n_mod" "$n_missing" "$n_new"
    local first=1 st p
    while IFS=$'\t' read -r st p _; do
      [ -n "$st" ] || continue
      [ "$st" = clean ] && continue
      [ $first -eq 1 ] || printf ','; first=0
      printf '{"state":"%s","id":"%s"}' "$st" "$(jesc "$p")"
    done <<<"$lines"
    printf ']}\n'
  else
    local st p lp
    while IFS=$'\t' read -r st p lp; do
      [ -n "$st" ] || continue
      [ "$st" = clean ] && continue
      printf '%-9s %s\n' "$st" "$p"
    done <<<"$lines"
    printf '%s clean, %s modified, %s missing, %s new\n' "$n_clean" "$n_mod" "$n_missing" "$n_new"
    [ $((n_mod + n_missing + n_new)) -gt 0 ] && echo "push them with: $PROG sync" >&2
  fi
  return 0
}

# ------------------------------------------------------------------ sync (bulk put)
cmd_sync() {
  local include="" exclude="" force=0 remote=0 dry=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --select) include="$2"; shift ;;
      --select=*) include="${1#*=}" ;;
      --exclude) exclude="$2"; shift ;;
      --exclude=*) exclude="${1#*=}" ;;
      --force) force=1 ;;
      --remote) remote=1 ;;
      --dry-run|-n) dry=1 ;;
      --to) MVS_MIRROR="$2"; shift ;;
      -*) echo "sync: unknown option $1" >&2; exit 2 ;;
    esac
    shift
  done
  mirror_init || exit 2
  mirror_need_manifest
  _sel_load "$include" "$exclude"

  # collect what changed
  local work; work=$(mktemp)
  local id ds mem kind sha bytes local lsha
  while IFS=$'\t' read -r id ds mem kind sha bytes _ts; do
    [ -n "$id" ] || continue
    [ "$mem" = "-" ] && mem=""
    [ "$sha" = "-" ] && sha=""
    _selected "$ds" "$mem" || continue
    local=$(mirror_local_path "$kind" "$ds" "$mem")
    [ -f "$local" ] || { _log "missing locally, skipping $id"; continue; }
    lsha=$(_sha "$local")
    [ "$lsha" = "$sha" ] && continue
    printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$kind" "$local" "${sha:--}" "${mem:--}" >> "$work"
  done < <(mirror_files)

  # new local files that the manifest does not know about
  local n d f rel
  while IFS=$'\t' read -r n kind _ _ _ _; do
    [ -n "$n" ] || continue
    [ "$kind" = PO ] || continue
    [ -d "$MVS_MIRROR/$n" ] || continue
    for f in "$MVS_MIRROR/$n"/*; do
      [ -f "$f" ] || continue
      rel="$n/${f##*/}"
      mirror_lookup "$rel" | grep -q . && continue
      _selected "$n" "${f##*/}" || continue
      printf '%s\t%s\t%s\t%s\t%s\n' "$rel" MEM "$f" "-" "${f##*/}" >> "$work"
    done
  done < <(mirror_datasets)

  local total; total=$(awk 'END{print NR}' "$work")   # grep -c would print 0 *and* exit 1
  if [ "$total" = 0 ]; then
    [ "$JSON" = 1 ] && printf '{"pushed":0,"failed":0,"conflicts":0}\n' || echo "nothing to push"
    rm -f "$work"; _sel_free; return 0
  fi

  if [ "$dry" = 1 ]; then
    while IFS=$'\t' read -r id _ _ _ _; do printf 'would push %s\n' "$id"; done < "$work"
    rm -f "$work"; _sel_free; return 0
  fi

  need_pass
  mvs_login || { rm -f "$work"; _sel_free; exit $?; }

  local pushed=0 failed=0 conflicts=0 rc=0 total_n done_n=0
  total_n=$(awk 'END{print NR}' "$work")
  while IFS=$'\t' read -r id kind local sha mem; do
    [ -n "$id" ] || continue
    [ "$sha" = "-" ] && sha=""
    [ "$mem" = "-" ] && mem=""
    # a sequential dataset is addressed by name, a member as DS(MEM)
    local spec two=0
    if [ "$kind" = MEM ]; then
      two=1
      spec="$(printf '%s' "$id" | sed 's#/.*##')($mem)"
    else
      spec="$id"
    fi
    [ -n "$sha" ] && [ "$sha" = "-" ] && sha=""
    done_n=$((done_n + 1))
    _progress file "$done_n/$total_n $id"
    if _cancel_requested; then
      _progress cancel "stopped after $((done_n - 1))/$total_n file(s)"
      failed=$((failed + 1)); rc=130
      break
    fi
    _log "sync $id (expect ${sha:-none}, two-phase=$two)"
    if mirror_put_one "$spec" "$local" "$sha" "$force" "$two"; then
      pushed=$((pushed+1))
      mirror_manifest_touch "$id" "${id%%/*}" "$mem" "$kind" "$PUT_SHA" "$(wc -c <"$local")"
      [ "$JSON" = 1 ] || printf 'pushed %s\n' "$id"
    else
      case $? in
        6) conflicts=$((conflicts+1)) ;;
        *) failed=$((failed+1)) ;;
      esac
      rc=7
      [ "$JSON" = 1 ] || printf 'failed %s\n' "$id" >&2
    fi
  done < "$work"
  rm -f "$work"
  _sel_free

  if [ "$JSON" = 1 ]; then
    printf '{"pushed":%s,"failed":%s,"conflicts":%s}\n' "$pushed" "$failed" "$conflicts"
  else
    printf 'pushed %s, failed %s, conflicts %s\n' "$pushed" "$failed" "$conflicts"
  fi
  [ "$conflicts" -gt 0 ] && exit 6
  exit "$rc"
}
