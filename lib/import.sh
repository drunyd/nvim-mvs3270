#!/usr/bin/env bash
# Import: push the files of the project mirror that are not on MVS yet - creating the
# datasets they need. Design and decisions: docs/IMPORT.md.
#
# The folder is the plan: a directory whose name is a valid dataset is a PDS, a file inside it
# is a member, a file in the mirror root whose name is a valid dataset is a sequential dataset.
# Two control files sit next to them:
#   .mvs-hold   one path per line (a dataset name parks the whole PDS) - "do not upload now"
#   .mvs-map    "path = TARGET[(MEMBER)]"  and  "dcb DATASET = FB 80 3120 DIR 10 TRACKS(5,5)"
#
# Nothing is renamed or truncated to fit MVS: a name that is not legal is "unmapped" and is
# never uploaded until it is mapped.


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

IMP_TMP=""
IMP_HOLD=""
IMP_MAP=""
IMP_DCB=""
IMP_SEL=""
IMP_EXCL=""

# TSV fields are never empty: a tab is IFS whitespace, so `read` collapses two adjacent
# delimiters and every column after an empty field shifts. "-" stands for empty.
_imp_dash() { printf '%s' "${1:--}"; }
_imp_undash() { case "$1" in -) printf '' ;; *) printf '%s' "$1" ;; esac; }

# ------------------------------------------------------------------ names
_imp_valid_ds() { # qualifiers of 1-8, uppercase A-Z 0-9 $ # @, first char not a digit, <=44
  local d="$1"
  [ -n "$d" ] && [ ${#d} -le 44 ] || return 1
  printf '%s' "$d" | grep -qE '^[A-Z@#$][A-Z0-9@#$]{0,7}(\.[A-Z@#$][A-Z0-9@#$]{0,7})*$'
}

_imp_valid_member() {
  printf '%s' "$1" | grep -qE '^[A-Z0-9@#$]{1,8}$'
}

_imp_member_target() { # <filename> -> legal member name, or empty when it cannot be one
  local n
  n=$(printf '%s' "$1" | tr 'a-z' 'A-Z')
  if _imp_valid_member "$n"; then printf '%s' "$n"; return 0; fi
  case "$n" in
    *.*) n="${n%%.*}" ;;
  esac
  if _imp_valid_member "$n"; then printf '%s' "$n"; return 0; fi
  return 1
}

_imp_suggest_member() { # uppercase, extension dropped, invalid characters removed
  local base="${1##*/}"
  base="${base%%.*}"
  base=$(printf '%s' "$base" | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9@#$')
  printf '%s' "${base:0:8}"
}

# ------------------------------------------------------------------ control files
_imp_load_hold() {
  IMP_HOLD=$(mktemp)
  local f="$MVS_MIRROR/.mvs-hold"
  if [ -r "$f" ]; then
    sed -e 's/#.*$//' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' "$f" | grep -v '^$' > "$IMP_HOLD" || true
  fi
  return 0
}

_imp_held() { # <path>; also true when a parent directory is held
  [ -s "$IMP_HOLD" ] || return 1
  local p="$1"
  while [ -n "$p" ]; do
    grep -qxF -- "$p" "$IMP_HOLD" && return 0
    case "$p" in */*) p="${p%/*}" ;; *) return 1 ;; esac
  done
  return 1
}

_imp_load_map() {
  IMP_MAP=$(mktemp); : > "$IMP_MAP"
  IMP_DCB=$(mktemp); : > "$IMP_DCB"
  local f="$MVS_MIRROR/.mvs-map"
  [ -r "$f" ] || return 0
  local line key val
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line=$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    [ -n "$line" ] || continue
    case "$line" in
      *=*) ;;
      *) _log "map: ignoring line without '=': $line"; continue ;;
    esac
    key=$(printf '%s' "${line%%=*}" | sed -e 's/[[:space:]]*$//')
    val=$(printf '%s' "${line#*=}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case "$key" in
      dcb\ *) printf '%s\t%s\n' "$(printf '%s' "${key#dcb }" | tr 'a-z' 'A-Z')" "$val" >> "$IMP_DCB" ;;
      *)      printf '%s\t%s\n' "$key" "$val" >> "$IMP_MAP" ;;
    esac
  done < "$f"
  return 0
}

_imp_map_lookup() {
  [ -s "$IMP_MAP" ] || return 0
  awk -F'\t' -v p="$1" '$1 == p { print $2; exit }' "$IMP_MAP"
}

_imp_dcb_lookup() {
  [ -s "$IMP_DCB" ] || return 0
  awk -F'\t' -v d="$1" '$1 == d { print $2; exit }' "$IMP_DCB"
}

_imp_default_dcb() { # <ds> <PO|PS> - defaults by the last qualifier (docs/IMPORT.md §5)
  local ds="$1" kind="$2" q="${1##*.}" recfm=FB lrecl=80 blk=8000
  if [ "$kind" = PO ]; then
    case "$q" in
      JCL|CNTL|CSD|JOB) recfm=FB; lrecl=80; blk=3120 ;;
      COBOL|CBL|ASM|PLI|PL1|REXX|REX|MACLIB) recfm=FB; lrecl=80; blk=27920 ;;
    esac
  fi
  if [ "$kind" = PO ]; then
    printf '%s %s %s DIR 10 TRACKS(5,5)' "$recfm" "$lrecl" "$blk"
  else
    printf '%s %s %s TRACKS(5,5)' "$recfm" "$lrecl" "$blk"
  fi
}

# ------------------------------------------------------------------ scan
# rows.tsv: local, ds, member, kind, state, note, suggest
_imp_scan() {
  local rows="$IMP_TMP/rows.tsv"; : > "$rows"
  local entry base rel ds f m

  for entry in "$MVS_MIRROR"/*; do
    [ -e "$entry" ] || continue
    base="${entry##*/}"
    case "$base" in .*) continue ;; esac            # manifest, hold, map, .git ...

    if [ -d "$entry" ]; then
      ds=$(_imp_map_lookup "$base"); ds="${ds%%(*}"
      [ -n "$ds" ] || ds="$base"
      if ! _imp_valid_ds "$ds"; then
        local nf=0
        for f in "$entry"/*; do
          [ -f "$f" ] || continue
          nf=$((nf + 1))
          printf '%s\t-\t-\tMEM\tunmapped\t%s\t%s\n' \
            "$base/${f##*/}" "parent directory '$base' is not a dataset name" \
            "$(_imp_suggest_member "${f##*/}")" >> "$rows"
        done
        [ "$nf" -gt 0 ] || printf '%s\t-\t-\tPO\tunmapped\t%s\t-\n' "$base" \
          "directory name is not a valid dataset (and it is empty)" >> "$rows"
        continue
      fi
      for f in "$entry"/*; do
        [ -f "$f" ] || continue
        rel="$base/${f##*/}"
        m="${f##*/}"
        if target=$(_imp_member_target "$m"); then
          printf '%s\t%s\t%s\tMEM\tcandidate\t-\t-\n' "$rel" "$ds" "$target" >> "$rows"
        else
          printf '%s\t%s\t-\tMEM\tunmapped\t%s\t%s\n' "$rel" "$ds" \
            "member name is not 1-8 chars of A-Z 0-9 @ # \$" "$(_imp_suggest_member "$m")" >> "$rows"
        fi
      done
    else
      ds=$(_imp_map_lookup "$base"); ds="${ds%%(*}"
      [ -n "$ds" ] || ds="$base"
      if _imp_valid_ds "$ds"; then
        printf '%s\t%s\t-\tPS\tcandidate\t-\t-\n' "$base" "$ds" >> "$rows"
      else
        printf '%s\t-\t-\tPS\tunmapped\t%s\t%s\n' "$base" \
          "file name is not a valid dataset name" "$(_imp_suggest_member "$base")" >> "$rows"
      fi
    fi
  done

  # mappings make a path reachable that the rules could not name (e.g. install/hello.jcl)
  if [ -s "$IMP_MAP" ]; then
    local p target tds tmem
    while IFS=$'\t' read -r p target; do
      [ -f "$MVS_MIRROR/$p" ] || continue
      case "$target" in
        *"("*")") tds="${target%%(*}"; tmem="${target#*(}"; tmem="${tmem%)}" ;;
        *) tds="$target"; tmem="" ;;
      esac
      if [ -n "$tmem" ]; then
        printf '%s\t%s\t%s\tMEM\tcandidate\tmapped\t-\n' "$p" "$tds" "$tmem" >> "$rows"
      else
        printf '%s\t%s\t-\tPS\tcandidate\tmapped\t-\n' "$p" "$tds" >> "$rows"
      fi
    done < "$IMP_MAP"
  fi

  # a mapped row replaces the derived row for the same path
  awk -F'\t' '{ line[NR] = $0; path[NR] = $1; mapped[NR] = ($6 == "mapped") }
    END { for (i = 1; i <= NR; i++) if (mapped[i]) drop[path[i]] = 1
          for (i = 1; i <= NR; i++) { if (mapped[i]) { print line[i]; continue }
                                     if (!(path[i] in drop)) print line[i] } }' "$rows" > "$rows.tmp"
  mv "$rows.tmp" "$rows"
}

# ------------------------------------------------------------------ plan
# Adds held / binary / unmapped / collision / synced / modified / upload.
_imp_ignored_row() { # <ds> <member>; the manifest's ignore list (from :MvsForget)
  [ -s "$IMP_TMP/manifest-ignored.tsv" ] || return 1
  local id="$1"; [ -n "$2" ] && id="$1/$2"
  awk -F'\t' -v d="$1" -v i="$id" '$1 == d || $1 == i { f = 1 } END { exit(f ? 0 : 1) }' \
    "$IMP_TMP/manifest-ignored.tsv"
}

_imp_plan_local() {
  local rows="$IMP_TMP/rows.tsv" out="$IMP_TMP/plan.tsv"
  : > "$out"
  mirror_files > "$IMP_TMP/manifest-files.tsv"
  mirror_ignored > "$IMP_TMP/manifest-ignored.tsv"
  local rel ds mem kind state note suggest path id have sha
  local -A seen=()

  while IFS=$'\t' read -r rel ds mem kind state note suggest; do
    [ -n "$rel" ] || continue
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    path="$MVS_MIRROR/$rel"

    if [ "$state" = candidate ]; then
      if _imp_ignored_row "$ds" "$mem"; then
        state=ignored; note="forgotten (:MvsForget) - still in .mvs-mirror.json"
      elif _imp_held "$rel" || { [ -n "$ds" ] && _imp_held "$ds"; }; then
        state=held
      elif _mirror_looks_binary "$path"; then
        state=binary
      fi
    fi

    if [ "$state" = candidate ]; then
      id="$ds"; [ -n "$mem" ] && id="$ds/$mem"
      if [ -n "${seen[$id]:-}" ]; then
        state=collision; note="same target as ${seen[$id]}"
      else
        seen[$id]="$rel"
        have=$(awk -F'\t' -v i="$id" '$1 == i { print $5; exit }' "$IMP_TMP/manifest-files.tsv")
        if [ -n "$have" ]; then
          sha=$(_sha "$path")
          if [ "$have" = "$sha" ]; then state=synced; else state=modified; fi
        else
          state=upload
        fi
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$rel" "$(_imp_dash "$ds")" "$(_imp_dash "$mem")" "$kind" "$state" \
      "$(_imp_dash "$note")" "$(_imp_dash "$suggest")" >> "$out"
  done < "$rows"

  # a collision is mutual: mark every row that shares the target
  awk -F'\t' -v OFS='\t' '{ line[NR] = $0; mem = ($3 == "-") ? "" : "/" $3; id[NR] = $2 mem; st[NR] = $5
      if ($5 == "upload" || $5 == "modified" || $5 == "collision") cnt[id[NR]]++ }
    END { for (i = 1; i <= NR; i++) {
            if ((st[i] == "upload" || st[i] == "modified" || st[i] == "collision") && cnt[id[i]] > 1) {
              n = split(line[i], f, "\t"); f[5] = "collision"
              if (f[6] == "") f[6] = "another local file has the same target"
              o = ""; for (j = 1; j <= 7; j++) { o = o (j > 1 ? OFS : "") f[j] }
              print o; continue
            }
            print line[i] } }' "$out" > "$out.tmp"
  mv "$out.tmp" "$out"
  IMP_PLAN="$out"
}

# Fills in whether each dataset exists (and with which DCB) for the rows that would be written.
_imp_plan_host() {
  local ds_cache="$IMP_TMP/ds.tsv"; : > "$ds_cache"
  # every dataset any row points at, including the ones the manifest calls synced: the
  # dataset may have been deleted on the host since, and then the files are not synced
  awk -F'\t' '$2 != "-" && $2 != "" { print $2 "\t" $4 }' "$IMP_PLAN" | sort -u > "$IMP_TMP/datasets.tsv"

  local ds kind dskind existing dcb hrec hlre hblk
  while IFS=$'\t' read -r ds kind; do
    [ -n "$ds" ] || continue
    dskind=PO; [ "$kind" = PS ] && dskind=PS
    existing=create
    if mvs_tso "LISTDS '$ds'" >/dev/null 2>&1 && [ -s "$MVS_OUT" ] \
       && grep -q -- '--RECFM-LRECL-BLKSIZE-DSORG' "$MVS_OUT" \
       && ! grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56' "$MVS_OUT"; then
      existing=exists
      read -r hrec hlre hblk _ <<<"$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print}' "$MVS_OUT")"
      dcb="$hrec $hlre $hblk"
      if [ "$dskind" = PO ]; then dcb="$dcb DIR 10 TRACKS(5,5)"; else dcb="$dcb TRACKS(5,5)"; fi
    else
      dcb="$(_imp_dcb_lookup "$ds")"
      [ -n "$dcb" ] || dcb="$(_imp_default_dcb "$ds" "$dskind")"
    fi
    printf '%s\t%s\t%s\t%s\n' "$ds" "$kind" "$existing" "$dcb" >> "$ds_cache"
  done < "$IMP_TMP/datasets.tsv"

  local out="$IMP_TMP/final.tsv"; : > "$out"
  local rel mem kind state note suggest dstate ddcb
  while IFS=$'\t' read -r rel ds mem kind state note suggest; do
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    dstate="-"; ddcb=""
    if [ -n "$ds" ]; then
      dstate=$(awk -F'\t' -v d="$ds" '$1 == d { print $3; exit }' "$ds_cache")
      ddcb=$(awk -F'\t' -v d="$ds" '$1 == d { print $4; exit }' "$ds_cache")
      [ -n "$dstate" ] || dstate="-"
      # "synced" is only true while the dataset exists on the host
      if [ "$state" = synced ] && [ "$dstate" = create ]; then
        state=upload; note="dataset is gone from the host"
      fi
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$rel" "$(_imp_dash "$ds")" "$(_imp_dash "$mem")" "$kind" "$state" \
      "$(_imp_dash "$note")" "$(_imp_dash "$suggest")" "$dstate" "$(_imp_dash "$ddcb")" >> "$out"
  done < "$IMP_PLAN"
  IMP_PLAN="$out"
}

# The panel has to open instantly and without a session, so the plan is built from the folder
# and the manifest alone; `mvs stage --check` adds what only the host knows.
_imp_plan_local_only() {
  local out="$IMP_TMP/final.tsv"; : > "$out"
  local rel ds mem kind state note suggest ddcb dskind
  while IFS=$'\t' read -r rel ds mem kind state note suggest; do
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    ddcb=""; dskind=PO; [ "$kind" = PS ] && dskind=PS
    if [ -n "$ds" ]; then
      ddcb="$(_imp_dcb_lookup "$ds")"
      [ -n "$ddcb" ] || ddcb="$(_imp_default_dcb "$ds" "$dskind")"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$rel" "$(_imp_dash "$ds")" "$(_imp_dash "$mem")" "$kind" "$state" \
      "$(_imp_dash "$note")" "$(_imp_dash "$suggest")" "-" "$(_imp_dash "$ddcb")" >> "$out"
  done < "$IMP_PLAN"
  IMP_PLAN="$out"
}

_imp_plan() { # local + what only the host knows
  IMP_TMP=$(mktemp -d "${TMPDIR:-/tmp}/mvs.import.XXXXXX")
  _imp_load_hold
  _imp_load_map
  _imp_scan
  _imp_plan_local
  _imp_plan_host
}

_imp_plan_no_host() {
  IMP_TMP=$(mktemp -d "${TMPDIR:-/tmp}/mvs.import.XXXXXX")
  _imp_load_hold
  _imp_load_map
  _imp_scan
  _imp_plan_local
  _imp_plan_local_only
}

_imp_cleanup() {
  [ -n "$IMP_TMP" ] && rm -rf "$IMP_TMP"
  [ -n "$IMP_HOLD" ] && rm -f "$IMP_HOLD"
  [ -n "$IMP_MAP" ] && rm -f "$IMP_MAP"
  [ -n "$IMP_DCB" ] && rm -f "$IMP_DCB"
  IMP_TMP=""; IMP_HOLD=""; IMP_MAP=""; IMP_DCB=""
}

_imp_selected() { # <ds> <member>; the lists may use DS/MEMBER or DS(MEMBER)
  local ds="$1" mem="$2"
  local sel_norm excl_norm
  sel_norm=$(printf '%s' "$IMP_SEL" | tr ',' '\n' | sed -E 's/^(.*)\((.*)\)$/\1\/\2/')
  excl_norm=$(printf '%s' "$IMP_EXCL" | tr ',' '\n' | sed -E 's/^(.*)\((.*)\)$/\1\/\2/')
  if [ -n "$IMP_EXCL" ]; then
    printf '%s\n' "$excl_norm" | grep -qxF -- "$ds" && return 1
    [ -n "$mem" ] && printf '%s\n' "$excl_norm" | grep -qxF -- "$ds/$mem" && return 1
  fi
  [ -z "$IMP_SEL" ] && return 0
  printf '%s\n' "$sel_norm" | grep -qxF -- "$ds" && return 0
  [ -n "$mem" ] && printf '%s\n' "$sel_norm" | grep -qxF -- "$ds/$mem" && return 0
  return 1
}

# ------------------------------------------------------------------ stage
cmd_stage() {
  local include="" exclude="" to="" check=0 go=0
  local -a go_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --select) include="$2"; shift ;;
      --select=*) include="${1#*=}" ;;
      --exclude) exclude="$2"; shift ;;
      --exclude=*) exclude="${1#*=}" ;;
      --to) to="$2"; shift ;;
      --to=*) to="${1#*=}" ;;
      --check) check=1 ;;
      --go) go=1 ;;
      --force) go_args+=(--force) ;;
      --dry-run|-n) go_args+=(--dry-run) ;;
      -*) echo "stage: unknown option $1" >&2; exit 2 ;;
    esac
    shift
  done
  [ "$go" = 1 ] && { _imp_go "$include" "$exclude" "$to" "${go_args[@]}"; exit $?; }
  if [ -n "$to" ]; then mirror_init "$to" || exit 2; else mirror_init || exit 2; fi
  IMP_SEL="$include"; IMP_EXCL="$exclude"
  [ -d "$MVS_MIRROR" ] || { echo "stage: no mirror at $MVS_MIRROR" >&2; exit 2; }
  if [ "$check" = 1 ]; then
    need_pass
    mvs_login || exit $?
    _imp_plan
  else
    # no session: the plan comes from the folder and the manifest
    _imp_plan_no_host
  fi

  local rel ds mem kind state note suggest dstate ddcb
  local n_up=0 n_held=0 n_synced=0 n_blocked=0 n_create=0
  while IFS=$'\t' read -r rel ds mem kind state note suggest dstate ddcb; do
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    [ "$ddcb" = - ] && ddcb=""
    [ -n "$rel" ] || continue
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    [ "$ddcb" = - ] && ddcb=""
    _imp_selected "$ds" "$mem" || continue
    case "$state" in
      upload|modified)
        n_up=$((n_up + 1))
        if [ "$dstate" = create ] && ! printf '%s\n' "${_create_seen:-}" | grep -qxF "$ds"; then
          _create_seen="${_create_seen:-}$ds"$'\n'
          n_create=$((n_create + 1))
        fi ;;
      held|ignored) n_held=$((n_held + 1)) ;;
      synced) n_synced=$((n_synced + 1)) ;;
      *) n_blocked=$((n_blocked + 1)) ;;
    esac
  done < "$IMP_PLAN"

  if [ "$JSON" = 1 ]; then
    printf '{"root":"%s","rows":[' "$(jesc "$(mirror_rel_root)")"
    local first=1 target mapped
    while IFS=$'\t' read -r rel ds mem kind state note suggest dstate ddcb; do
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    [ "$ddcb" = - ] && ddcb=""
      [ -n "$rel" ] || continue
      _imp_selected "$ds" "$mem" || continue
      [ $first -eq 1 ] || printf ','; first=0
      target=""; [ -n "$ds" ] && { target="$ds"; [ -n "$mem" ] && target="$ds($mem)"; }
      mapped=false; [ "$note" = mapped ] && mapped=true
      printf '{"local":"%s","target":"%s","kind":"%s","state":"%s","dataset":"%s","dcb":"%s","mapped":%s,"suggest":"%s"}' \
        "$(jesc "$rel")" "$(jesc "$target")" "$kind" "$state" "$dstate" "$(jesc "$ddcb")" \
        "$mapped" "$(jesc "$suggest")"
    done < "$IMP_PLAN"
    printf ']}\n'
  else
    local mark target extra
    while IFS=$'\t' read -r rel ds mem kind state note suggest dstate ddcb; do
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    [ "$ddcb" = - ] && ddcb=""
      [ -n "$rel" ] || continue
      _imp_selected "$ds" "$mem" || continue
      case "$state" in
        upload|modified) mark="[x]" ;;
        held) mark="[ ]" ;;
        synced) mark="[=]" ;;
        ignored) mark="[ ]" ;;
        *) mark="[?]" ;;
      esac
      target="$rel"; [ -n "$ds" ] && target="$ds"; [ -n "$mem" ] && target="$ds($mem)"
      local dstxt="$dstate"
      [ -z "$dstxt" ] || [ "$dstxt" = "-" ] && dstxt="host?"
      case "$state" in
        upload) extra="-> $dstxt ${ddcb}" ;;
        modified) extra="-> modified, $dstxt ${ddcb}" ;;
        held) extra="held" ;;
        ignored) extra="ignored - $note" ;;
        synced) extra="synced" ;;
        unmapped) extra="unmapped${suggest:+ (suggested: $suggest)}  [$note]" ;;
        collision) extra="collision - $note" ;;
        binary) extra="binary content, not uploaded" ;;
      esac
      local base="${rel##*/}" dir_rel="${rel%/*}" note2=""
      if [ -n "$mem" ] && [ "$mem" != "$base" ]; then
        if [ "$dir_rel" = "$rel" ]; then note2=" (renamed from $base)"; else note2=" (renamed from $base)"; fi
      fi
      printf '%s %-40s %-32s %s%s\n' "$mark" "$rel" "$target" "$extra" "$note2"
    done < "$IMP_PLAN"
    if [ "$check" = 1 ]; then
      printf '\n  %s to upload (%s dataset(s) to create), %s held, %s synced, %s blocked\n' \
        "$n_up" "$n_create" "$n_held" "$n_synced" "$n_blocked"
    else
      printf '\n  %s to upload, %s held, %s synced, %s blocked - host not checked (--check)\n' \
        "$n_up" "$n_held" "$n_synced" "$n_blocked"
    fi
  fi
  _imp_cleanup
  return 0
}

# ------------------------------------------------------------------ stage --go
_imp_go() { # _imp_go <include> <exclude> <to> [--force] [--dry-run]
  local include="$1" exclude="$2" to="$3"; shift 3
  local dry=0 force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run|-n) dry=1 ;;
      --force) force=1 ;;
      *) echo "stage --go: unknown option $1" >&2; exit 2 ;;
    esac
    shift
  done
  if [ -n "$to" ]; then mirror_init "$to" || exit 2; else mirror_init || exit 2; fi
  IMP_SEL="$include"; IMP_EXCL="$exclude"

  # nothing to do is decided from the folder: no session, no logon, no host traffic
  _imp_plan_no_host
  local n_todo=0
  while IFS=$'\t' read -r rel ds mem kind state note suggest dstate ddcb; do
    [ -n "$rel" ] || continue
    ds=$(_imp_undash "$ds"); mem=$(_imp_undash "$mem")
    _imp_selected "$ds" "$mem" || continue
    case "$state" in upload|modified) n_todo=$((n_todo + 1)) ;; esac
  done < "$IMP_PLAN"
  _imp_cleanup
  if [ "$n_todo" -eq 0 ]; then
    if [ "$JSON" = 1 ]; then
      printf '{"uploaded":0,"failed":0,"created":0,"skipped":0}\n'
    else
      printf 'nothing to upload\n'
    fi
    return 0
  fi

  need_pass
  mvs_login || exit $?
  _imp_plan

  local work="$IMP_TMP/work.tsv"; : > "$work"
  local rel ds mem kind state note suggest dstate ddcb
  while IFS=$'\t' read -r rel ds mem kind state note suggest dstate ddcb; do
    [ "$ds" = - ] && ds=""; [ "$mem" = - ] && mem=""
    [ "$note" = - ] && note=""; [ "$suggest" = - ] && suggest=""
    [ "$ddcb" = - ] && ddcb=""
    [ -n "$rel" ] || continue
    _imp_selected "$ds" "$mem" || continue
    case "$state" in
      upload|modified)
        # a file that came from the host is protected by its manifest hash, exactly like
        # sync; a brand-new local file has no expectation, so it is simply written
        local expect="-"
        if [ "$state" = modified ]; then
          expect=$(mirror_lookup "$ds$( [ -n "$mem" ] && printf '/%s' "$mem" )" | cut -f5)
          [ -z "$expect" ] && expect="-"
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$rel" "$ds" "$(_imp_dash "$mem")" "$kind" "$dstate" "$ddcb" "$expect" >> "$work" ;;
    esac
  done < "$IMP_PLAN"

  local total; total=$(awk 'END{print NR}' "$work")
  if [ "$total" = 0 ]; then
    if [ "$JSON" = 1 ]; then printf '{"uploaded":0,"failed":0,"created":0}\n'; else echo "nothing to upload"; fi
    _imp_cleanup
    return 0
  fi

  if [ "$dry" = 1 ]; then
    while IFS=$'\t' read -r rel ds mem kind dstate ddcb _expect; do
      [ "$mem" = - ] && mem=""
      [ "$dstate" = create ] && printf 'would create %s  (%s)\n' "$ds" "$ddcb"
      printf 'would upload %s\n' "$rel"
    done < "$work"
    _imp_cleanup
    return 0
  fi

  # 1. the datasets that do not exist yet
  local created=0
  awk -F'\t' '$5 == "create" { print $2 "\t" $4 "\t" $6 }' "$work" | sort -u > "$IMP_TMP/create.tsv"
  while IFS=$'\t' read -r ds kind ddcb; do
    [ -n "$ds" ] || continue
    local recfm lrecl blk dir space args=()
    recfm=$(printf '%s' "$ddcb" | awk '{print $1}')
    lrecl=$(printf '%s' "$ddcb" | awk '{print $2}')
    blk=$(printf '%s' "$ddcb" | awk '{print $3}')
    dir=$(printf '%s' "$ddcb" | grep -oE 'DIR [0-9]+' | grep -oE '[0-9]+')
    space=$(printf '%s' "$ddcb" | grep -oE 'TRACKS\([0-9]+,[0-9]+\)' | sed 's/TRACKS(//;s/)//')
    [ -n "$recfm" ] && args+=(--recfm "$recfm")
    [ -n "$lrecl" ] && args+=(--lrecl "$lrecl")
    [ -n "$blk" ] && args+=(--blksize "$blk")
    [ -n "$dir" ] && args+=(--dir "$dir")
    [ -n "$space" ] && args+=(--space "$space")
    [ "$kind" = PS ] && args+=(--ps)
    _log "alloc $ds ($ddcb)"
    if mvs_alloc "$ds" "${args[@]}"; then
      created=$((created + 1))
      [ "$JSON" = 1 ] || printf 'created %s\n' "$ds"
    else
      echo "upload: cannot create $ds - nothing uploaded" >&2
      _imp_cleanup
      exit 1
    fi
  done < "$IMP_TMP/create.tsv"

  # 2. the files
  local uploaded=0 failed=0 now spec id memdash bytes total_n done_n=0
  total_n=$(awk 'END{print NR}' "$work")
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  : > "$IMP_TMP/done.tsv"
  while IFS=$'\t' read -r rel ds mem kind dstate ddcb expect; do
    [ -n "$rel" ] || continue
    [ "$mem" = - ] && mem=""
    [ "$expect" = - ] && expect=""
    # A lower-case file name (or one with an extension) will be RENAMED to the member name
    # it gets on MVS - but only after the upload succeeded. Renaming first leaves an empty
    # or half-moved file behind when the transfer fails.
    local base="${rel##*/}" dir_rel="${rel%/*}" newrel=""
    if [ -n "$mem" ] && [ "$mem" != "$base" ]; then
      if [ "$dir_rel" = "$rel" ]; then newrel="$mem"; else newrel="$dir_rel/$mem"; fi
    fi
    spec="$ds"; [ -n "$mem" ] && spec="$ds($mem)"
    done_n=$((done_n + 1))
    _progress file "$done_n/$total_n $spec"
    if _cancel_requested; then
      _progress cancel "stopped after $((done_n - 1))/$total_n file(s)"
      failed=$((failed + 1))
      break
    fi
    _log "upload: $rel -> $spec (expect ${expect:-none})"
    if mirror_put_one "$spec" "$MVS_MIRROR/$rel" "$expect" "$force" "$([ "$kind" = MEM ] && echo 1 || echo 0)"; then
      sha="$PUT_SHA"; bytes=$(wc -c < "$MVS_MIRROR/$rel")
      if [ -n "$newrel" ]; then
        if mv "$MVS_MIRROR/$rel" "$MVS_MIRROR/$newrel" 2>/dev/null && [ -s "$MVS_MIRROR/$newrel" ]; then
          rel="$newrel"
          _log_add "renamed $base -> ${newrel##*/}"
          [ "$JSON" = 1 ] || printf 'renamed %s -> %s\n' "${dir_rel:+$dir_rel/}$base" "$newrel"
        else
          # never leave the upload's content in a file nobody expects
          [ -e "$MVS_MIRROR/$rel" ] || mv "$MVS_MIRROR/$newrel" "$MVS_MIRROR/$rel" 2>/dev/null || true
          echo "warning: uploaded ${newrel##*/}, could not rename the local file ${base}" >&2
        fi
      fi
      id="$ds"; memdash="-"; [ -n "$mem" ] && { id="$ds/$mem"; memdash="$mem"; }
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$ds" "$memdash" "$kind" "$sha" "$bytes" "$now" >> "$IMP_TMP/done.tsv"
      uploaded=$((uploaded + 1))
      [ "$JSON" = 1 ] || printf 'uploaded %s\n' "$rel"
    else
      failed=$((failed + 1))
      [ "$JSON" = 1 ] || printf 'failed   %s\n' "$rel" >&2
    fi
  done < "$work"

  # 3. record what landed, so the files are ordinary mirror files from now on
  [ -s "$IMP_TMP/done.tsv" ] && _imp_commit

  if [ "$JSON" = 1 ]; then
    printf '{"uploaded":%s,"failed":%s,"created":%s}\n' "$uploaded" "$failed" "$created"
  else
    printf 'uploaded %s, failed %s, datasets created %s\n' "$uploaded" "$failed" "$created"
  fi
  _imp_cleanup
  [ "$failed" -gt 0 ] && exit 7
  return 0
}

# Merge the uploaded files (and their datasets) into the mirror manifest.
_imp_commit() {
  _mf_mkdir_tmp
  mirror_datasets > "$MIRROR_TMP/datasets.tsv"
  mirror_skipped  > "$MIRROR_TMP/skipped.tsv"
  mirror_ignored  > "$MIRROR_TMP/ignored.tsv"
  mirror_files    > "$IMP_TMP/old-files.tsv"

  # datasets we touched: add a record when the manifest does not know them yet
  awk -F'\t' '{ print $2 }' "$IMP_TMP/done.tsv" | sort -u > "$IMP_TMP/touched-ds.txt"
  local ds recfm lrecl blk dsorg vol kind
  while IFS= read -r ds; do
    [ -n "$ds" ] || continue
    if awk -F'\t' -v d="$ds" '$1 == d { f = 1 } END { exit(f ? 0 : 1) }' "$MIRROR_TMP/datasets.tsv"; then
      continue
    fi
    recfm=-; lrecl=-; blk=-; dsorg=PO; vol=-
    if mvs_tso "LISTDS '$ds'" >/dev/null 2>&1 && [ -s "$MVS_OUT" ]; then
      read -r recfm lrecl blk dsorg <<<"$(awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print}' "$MVS_OUT")"
      vol=$(awk '/--VOLUMES--/{getline; gsub(/ /,""); print; exit}' "$MVS_OUT")
    fi
    kind=PO
    case "$dsorg" in *PO*) kind=PO ;; *) kind=PS ;; esac
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ds" "$kind" "${recfm:--}" "${lrecl:--}" "${blk:--}" "${vol:--}" \
      >> "$MIRROR_TMP/datasets.tsv"
  done < "$IMP_TMP/touched-ds.txt"

  # files: the replaced records go, the new ones follow
  awk -F'\t' 'NR == FNR { new[$1] = 1; next } !($1 in new)' "$IMP_TMP/done.tsv" "$IMP_TMP/old-files.tsv" \
    > "$MIRROR_TMP/files.tsv"
  cat "$IMP_TMP/done.tsv" >> "$MIRROR_TMP/files.tsv"

  mirror_manifest_write
  _mf_cleanup_tmp
}
