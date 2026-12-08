#!/usr/bin/env bash
# Host-side dataset backups: the data never leaves MVS.
#
# A backup is a whole extra dataset with the same DCB, made by a job:
#   PO (PDS/PDSE, load libraries, program objects) -> IEBCOPY  COPY INDD=... OUTDD=...
#   PS (sequential)                                -> IEBGENER
# The target name defaults to <DS>.<suffix>, the suffix from `backup_suffix` (default
# D%y%m%d, so D261208 today). It is only a default: the caller may pass DS@TARGET.
#
# Nothing is ever deleted or overwritten: an existing target is reported and skipped.
#
# Sourced by bin/mvs. Reuses the session from lib/session.sh and the carrier-PDS submit
# path that `alloc` uses.

BACKUP_SUFFIX=${MVS_BACKUP_SUFFIX:-D%y%m%d}
BACKUP_JOB_CARD=${MVS_BACKUP_JOB_CARD:-}

_bkp_valid_ds() { # same rule as the import module: qualifiers 1-8, <=44 chars
  local d="$1"
  [ -n "$d" ] && [ ${#d} -le 44 ] || return 1
  printf '%s' "$d" | grep -qE '^[A-Z@#$][A-Z0-9@#$]{0,7}(\.[A-Z@#$][A-Z0-9@#$]{0,7})*$'
}

_bkp_suffix() { # the suffix as it would be used now
  local s
  s=$(date +"$BACKUP_SUFFIX" 2>/dev/null) || return 1
  [ -n "$s" ] || return 1
  printf '%s' "$s"
}

_bkp_attrs() { # <ds> -> "recfm lrecl blksize dsorg" or empty when it does not exist
  mvs_tso "LISTDS '$1'" >/dev/null 2>&1 || return 1
  grep -q -- '--RECFM' "$MVS_OUT" || return 1
  grep -qiE 'NOT FOUND|NOT CATALOGED|IKJ56' "$MVS_OUT" && return 1
  awk '/--RECFM-LRECL-BLKSIZE-DSORG/{getline; print; exit}' "$MVS_OUT"
}

_bkp_exists() {
  local attrs; attrs=$(_bkp_attrs "$1") || return 1
  # a dataset that was never written reports DSORG=** - existence is the point here
  printf '%s\n' "$attrs" | grep -qE '^ *[A-Z]' || return 1
  printf '%s\n' "$attrs" | grep -qE '^ *\*\*' && return 1
  return 0
}

_bkp_member_count() { # 0 when it is not partitioned
  mvs_tso "LISTDS '$1' MEMBERS" >/dev/null 2>&1 || { printf '0'; return; }
  parse_members < "$MVS_OUT" 2>/dev/null | grep -c . || printf '0'
}

# host datasets whose last qualifier looks like a backup of <ds>, newest first
_bkp_host_list() { # <ds>
  local ds="$1" suffix_rec line name
  suffix_rec=$(_bkp_pattern)
  mvs_tso "LISTC LEVEL('$ds')" >/dev/null 2>&1 || return 1
  {
    grep -oE "(ENTRY|NONVSAM) +-* *$ds\.[A-Z0-9@#$.]+" "$MVS_OUT" | sed -E 's/^(ENTRY|NONVSAM) +-* *//'
  } | sort -u | grep -E "$suffix_rec" | while IFS= read -r name; do
    printf '%s\n' "$name"
  done
}

# The suffix pattern as an extended regex: %y %m %d %H %M become digits, the rest is literal.
_bkp_pattern() {
  local p="$BACKUP_SUFFIX" out="" c i=0
  while [ "$i" -lt ${#p} ]; do
    c="${p:$i:2}"
    case "$c" in
      %y|%m|%d|%H|%M) out="${out}[0-9][0-9]"; i=$((i + 2)); continue ;;
    esac
    c="${p:$i:1}"
    case "$c" in
      '.'|'*'|'+'|'?'|'('|')'|'['|']'|'{'|'}'|'|'|'^'|'$'|'\') out="${out}\\$c" ;;
      *) out="$out$c" ;;
    esac
    i=$((i + 1))
  done
  # a backup name ends with the finished suffix: accept an optional time tail as well
  printf '%s' "${out}$"
}

_bkp_job_card() { # <jobname>
  if [ -n "$BACKUP_JOB_CARD" ]; then
    printf '%s\n' "${BACKUP_JOB_CARD//@JOB@/$1}"
    return
  fi
  printf "//%s JOB (ACCT),'MVS3270 BACKUP'\n" "$1"
}

_bkp_jcl() { # from {ds,target,dsorg,recfm,lrecl,blksize} rows on stdin -> JCL on stdout
  local job="$1" n=0 ds target dsorg recfm lrecl blksize
  _bkp_job_card "$job"
  while IFS=$'\t' read -r ds target dsorg recfm lrecl blksize; do
    [ -n "$ds" ] || continue
    n=$((n + 1))
    local step; step=$(printf 'BK%04d' "$n")
    if [ "$dsorg" = PO ]; then
      printf '//%s EXEC PGM=IEBCOPY\n' "$step"
      printf '//SYSPRINT DD SYSOUT=*\n'
      printf '//SYSUT3   DD UNIT=SYSDA,SPACE=(CYL,(1,1))\n'
      printf '//SYSUT4   DD UNIT=SYSDA,SPACE=(CYL,(1,1))\n'
      printf '//IN       DD DSN=%s,DISP=SHR\n' "$ds"
      printf '//OUT      DD DSN=%s,DISP=(NEW,CATLG,DELETE),\n' "$target"
      printf '//            VOL=REF=%s,\n' "$ds"
      printf '//            DCB=%s,\n' "$ds"
      printf '//            SPACE=(CYL,(5,10,50),RLSE)\n' 
      printf '//SYSIN    DD *\n'
      printf '  COPY INDD=IN,OUTDD=OUT\n'
      printf '/*\n'
    else
      printf '//%s EXEC PGM=IEBGENER\n' "$step"
      printf '//SYSPRINT DD SYSOUT=*\n'
      printf '//SYSUT1   DD DSN=%s,DISP=SHR\n' "$ds"
      printf '//SYSUT2   DD DSN=%s,DISP=(NEW,CATLG,DELETE),\n' "$target"
      printf '//            VOL=REF=%s,\n' "$ds"
      printf '//            DCB=%s,\n' "$ds"
      printf '//            SPACE=(CYL,(5,10),RLSE)\n' 
      printf '//SYSIN    DD DUMMY\n'
    fi
  done
}

# The include list the panel passes (`--include ID[@TARGET][=w|=n],...`) as a TSV file:
# id, target (may be empty), want.
_bkp_include_tsv() { # <list> -> file
  local out; out=$(mktemp)
  [ -n "${1:-}" ] || { printf '' > "$out"; printf '%s' "$out"; return 0; }
  printf '%s\n' "$1" | tr ',' '\n' | while IFS= read -r item; do
    [ -n "$item" ] || continue
    local want=true target=""
    case "$item" in
      *=n) want=false; item="${item%=n}" ;;
      *=w) want=true;  item="${item%=w}" ;;
    esac
    case "$item" in
      *"@"*) target="${item#*@}"; item="${item%%@*}" ;;
    esac
    item=$(printf '%s' "$item" | tr 'a-z' 'A-Z')
    [ -n "$item" ] || continue
    printf '%s\t%s\t%s\n' "$item" "$target" "$want"
  done > "$out"
  printf '%s' "$out"
}

# The panel's rows: every dataset we know locally to have a backup or to be planned, plus the
# ones it passes in. Local only - one line per dataset:
#   id <TAB> target <TAB> want <TAB> at <TAB> exists
_bkp_plan_rows() { # <suffix> <include_tsv>
  local dfmt="$1" inc="$2" id target want at exists ids plan_line inc_line
  ids=$(mktemp)
  {
    mirror_backup_plan | cut -f1
    mirror_backups    | cut -f1
    [ -s "$inc" ] && cut -f1 "$inc"
  } | grep -v '^$' | awk '!seen[$0]++' > "$ids"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    target=""; want=true; at="-"; exists=false
    plan_line=$(mirror_backup_plan | awk -F'\t' -v i="$id" '$1 == i { print; exit }')
    if [ -n "$plan_line" ]; then
      target=$(printf '%s' "$plan_line" | cut -f2)
      want=$(printf '%s' "$plan_line" | cut -f3)
      at=$(printf '%s' "$plan_line" | cut -f4)
      exists=$(printf '%s' "$plan_line" | cut -f5)
    fi
    inc_line=$(awk -F'\t' -v i="$id" '$1 == i { print; exit }' "$inc" 2>/dev/null)
    if [ -n "$inc_line" ]; then
      local itarget iwant
      itarget=$(printf '%s' "$inc_line" | cut -f2)
      iwant=$(printf '%s' "$inc_line" | cut -f3)
      [ -n "$itarget" ] && target="$itarget"
      want="$iwant"
    fi
    [ -n "$target" ] || target="$id.$dfmt"
    [ -n "$at" ] || at="-"
    printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$target" "$want" "$at" "$exists"
  done < "$ids"
  rm -f "$ids"
}

# ------------------------------------------------------------------ commands
# mvs backup DS[@TARGET]... [--suffix S] [--dry-run] [--to DIR] [--json]
# mvs backup --list DS      list the backups found on the host for DS
cmd_backup() {
  local suffix="" dry=0 to="" list_ds="" plan=0 check=0 save=0 include="" n_ok=0 n_skip=0 rc=0 jobid="" carrier="" member=""
  local -a items=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --suffix) suffix="$2"; shift ;;
      --suffix=*) suffix="${1#*=}" ;;
      --dry-run|-n) dry=1 ;;
      --to) to="$2"; shift ;;
      --to=*) to="${1#*=}" ;;
      --plan) plan=1 ;;
      --check) check=1 ;;
      --save) save=1 ;;
      --include) include="$2"; shift ;;
      --include=*) include="${1#*=}" ;;
      --list) list_ds="$2"; shift ;;
      --list=*) list_ds="${1#*=}" ;;
      -*) echo "backup: unknown option $1" >&2; exit 2 ;;
      *) items+=("$1") ;;
    esac
    shift
  done
  [ -n "$suffix" ] && BACKUP_SUFFIX="$suffix"
  if [ -n "$to" ]; then mirror_init "$to" || exit 2; else mirror_init || exit 2; fi

  if [ "$plan" = 1 ]; then
    local inc; inc=$(_bkp_include_tsv "$include")
    local dfmt rows; dfmt=$(_bkp_suffix)
    rows=$(mktemp)
    _bkp_plan_rows "$dfmt" "$inc" > "$rows"
    if [ "$check" = 1 ]; then
      need_pass
      mvs_login || exit $?
      local catalog; catalog=$(mktemp); : > "$catalog"
      mvs_tso "LISTC LEVEL('$MVS_USER')" >/dev/null 2>&1 || true
      grep -oE "(ENTRY|NONVSAM) +-* *[A-Z0-9@#$]+\.[A-Z0-9@#$.]+" "$MVS_OUT" 2>/dev/null \
        | sed -E 's/^(ENTRY|NONVSAM) +-* *//' | sort -u > "$catalog"
      local checked; checked=$(mktemp)
      local id target want at exists found
      while IFS=$'\t' read -r id target want at exists; do
        [ -n "$id" ] || continue
        exists=false; grep -qxF -- "$target" "$catalog" && exists=true
        found=$(_bkp_host_list "$id" 2>/dev/null | tr '\n' ',' | sed 's/,$//')
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$target" "$want" \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$exists" "$found" >> "$checked"
        if [ "$exists" = true ]; then
          _progress note "$id: $target already exists on the host"
        fi
      done < "$rows"
      rm -f "$catalog"
      mv "$checked" "$rows"
    fi
    if [ "$save" = 1 ]; then
      # only what is picked is remembered: a row added by mask and left un-picked is not part
      # of the list, so the next :MvsBackup does not show it again
      local plain; plain=$(mktemp)
      cut -f1-5 "$rows" | awk -F'\t' '$3 != "false"' > "$plain"
      mirror_backup_plan_save "$plain"
      rm -f "$plain"
    fi
    if [ "$JSON" = 1 ]; then
      printf '{"root":"%s","suffix":"%s","checked":%s,"rows":[' \
        "$(jesc "$(mirror_rel_root)")" "$(jesc "$dfmt")" \
        "$([ "$check" = 1 ] && echo true || echo false)"
      local first=1
      while IFS=$'\t' read -r id target want at exists found; do
        [ -n "$id" ] || continue
        [ $first -eq 1 ] || printf ','; first=0
        [ "$at" = "-" ] && at=""
        printf '{"id":"%s","target":"%s","want":%s,"exists":%s,"at":"%s","found":[' \
          "$(jesc "$id")" "$(jesc "$target")" "${want:-true}" "${exists:-false}" "$at"
        local ffirst=1 f
        [ -n "$found" ] && while IFS= read -r f; do
          [ -n "$f" ] || continue
          [ $ffirst -eq 1 ] || printf ','; ffirst=0
          printf '"%s"' "$(jesc "$f")"
        done <<<"$(printf '%s' "$found" | tr ',' '\n')"
        printf ']}'
      done < "$rows"
      printf '],"backups":['
      local firstb=1 bid bto bat bjob bok
      while IFS=$'\t' read -r bid bto bat bjob bok; do
        [ -n "$bid" ] || continue
        [ $firstb -eq 1 ] || printf ','; firstb=0
        printf '{"id":"%s","to":"%s","at":"%s","job":"%s","ok":%s}' \
          "$(jesc "$bid")" "$(jesc "$bto")" "$bat" "$bjob" "$bok"
      done < <(mirror_backups)
      printf ']}\n'
    else
      local id target want at exists found
      while IFS=$'\t' read -r id target want at exists found; do
        [ -n "$id" ] || continue
        local tag=" "; [ "$want" = true ] && tag="*"
        printf '%s %-32s -> %-32s %s\n' "$tag" "$id" "$target" \
          "$([ "$exists" = true ] && echo 'exists on the host')"
      done < "$rows"
    fi
    rm -f "$rows" "$inc"
    return 0
  fi

  if [ -n "$list_ds" ]; then
    need_pass
    mvs_login || exit $?
    local found=0
    local names; names=$(_bkp_host_list "$list_ds")
    if [ "$JSON" = 1 ]; then
      printf '{"ds":"%s","host":[' "$(jesc "$list_ds")"
      local first=1 n
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        [ $first -eq 1 ] || printf ','; first=0
        printf '"%s"' "$(jesc "$n")"
        found=$((found + 1))
      done <<<"$names"
      printf ']}\n'
    else
      while IFS= read -r n; do
        [ -n "$n" ] || continue
        printf '%s\n' "$n"
        found=$((found + 1))
      done <<<"$names"
      [ "$found" -gt 0 ] || printf 'no backups of %s on the host\n' "$list_ds" >&2
    fi
    return 0
  fi

  [ "$plan" = 1 ] || [ ${#items[@]} -gt 0 ] || { echo "usage: backup DS[@TARGET]..." >&2; exit 2; }
  local work; work=$(mktemp)

  local dfmt; dfmt=$(_bkp_suffix) || { echo "backup: cannot expand the suffix '$BACKUP_SUFFIX'" >&2; exit 2; }
  need_pass
  mvs_login || exit $?

  local skipped="$work.skipped"; : > "$skipped"
  local ds target dsorg recfm lrecl blksize attrs
  local -a ok_targets=() ok_sources=()
  for item in "${items[@]}"; do
    ds="${item%%@*}"
    target=""
    case "$item" in *@*) target="${item#*@}" ;; esac
    ds=$(printf '%s' "$ds" | tr 'a-z' 'A-Z')
    [ -n "$target" ] || target="$ds.$dfmt"
    target=$(printf '%s' "$target" | tr 'a-z' 'A-Z')

    if ! _bkp_valid_ds "$ds"; then
      printf '%s\t%s\n' "$ds" "not a valid dataset name" >> "$skipped"; n_skip=$((n_skip + 1)); continue
    fi
    if ! attrs=$(_bkp_attrs "$ds"); then
      printf '%s\t%s\n' "$ds" "not catalogued on the host" >> "$skipped"; n_skip=$((n_skip + 1)); continue
    fi
    dsorg=$(printf '%s' "$attrs" | awk '{print $4}')
    recfm=$(printf '%s' "$attrs" | awk '{print $1}')
    lrecl=$(printf '%s' "$attrs" | awk '{print $2}')
    blksize=$(printf '%s' "$attrs" | awk '{print $3}')
    case "$dsorg" in
      PO) ;;
      PS) ;;
      '**') dsorg=PS ;;   # never opened: it is sequential, just not allocated yet
      *) printf '%s\t%s\n' "$ds" "DSORG=$dsorg is not supported (PO or PS)" >> "$skipped"
         n_skip=$((n_skip + 1)); continue ;;
    esac
    if ! _bkp_valid_ds "$target"; then
      printf '%s\t%s\n' "$ds" "target '$target' is not a valid dataset name" >> "$skipped"
      n_skip=$((n_skip + 1)); continue
    fi
    if [ "$target" = "$ds" ]; then
      printf '%s\t%s\n' "$ds" "the target is the dataset itself" >> "$skipped"; n_skip=$((n_skip + 1)); continue
    fi
    if _bkp_exists "$target"; then
      printf '%s\t%s\n' "$ds" "$target already exists" >> "$skipped"; n_skip=$((n_skip + 1)); continue
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ds" "$target" "$dsorg" "$recfm" "$lrecl" "$blksize" >> "$work"
    ok_targets+=("$target"); ok_sources+=("$ds")
  done

  if [ ! -s "$work" ]; then
    if [ "$JSON" = 1 ]; then
      printf '{"job":"","submitted":0,"ok":0,"failed":0,"skipped":['
      local first=1 id reason
      while IFS=$'\t' read -r id reason; do
        [ -n "$id" ] || continue
        [ $first -eq 1 ] || printf ','; first=0
        printf '{"id":"%s","reason":"%s"}' "$(jesc "$id")" "$(jesc "$reason")"
      done < "$skipped"
      printf ']}\n'
    else
      printf 'backup: nothing to do\n'
      while IFS=$'\t' read -r id reason; do
        [ -n "$id" ] && printf '  %s: %s\n' "$id" "$reason" >&2
      done < "$skipped"
    fi
    rm -f "$work" "$skipped"
    return 7
  fi

  local jcl; jcl=$(mktemp)
  _bkp_jcl "MVSBKP" < "$work" > "$jcl"

  if [ "$dry" = 1 ]; then
    cat "$jcl"
    rm -f "$jcl" "$work" "$skipped"
    return 0
  fi

  carrier=$(_alloc_carrier) || {
    echo "backup: no carrier PDS to submit the backup JCL from (set MVS_ALLOC_CARRIER)" >&2
    rm -f "$jcl" "$work" "$skipped"
    exit 3
  }
  member="B$(date +%N | cut -c1-6)"
  _progress note "submitting $(wc -l < "$work" | tr -d ' ') backup step(s) via $carrier($member)"
  if ! xfer_put "$carrier($member)" "$jcl"; then
    rm -f "$jcl" "$work" "$skipped"
    echo "backup: cannot write the JCL into $carrier" >&2
    exit 5
  fi
  rm -f "$jcl"
  local out
  mvs_tso "SUBMIT '$carrier($member)'" >/dev/null 2>&1
  out=$(cat "$MVS_OUT")
  mvs_tso "DELETE '$carrier($member)'" >/dev/null 2>&1
  jobid=$(printf '%s\n' "$out" | sed -n 's/.*(\(JOB[0-9][0-9]*\)).*/\1/p' | head -1)
  if ! printf '%s\n' "$out" | grep -qi 'SUBMITTED'; then
    echo "backup: SUBMIT did not accept the job" >&2
    printf '%s\n' "$out" >&2
    rm -f "$work" "$skipped"
    exit 5
  fi
  _progress job "$(basename "$carrier")($member) -> ${jobid:-submitted}"

  # wait for the datasets to appear (the job is asynchronous), then check the copy
  local i target2 src2 ok this_ok
  for i in $(seq 1 ${#ok_targets[@]}); do :; done
  i=0
  local -a done_ok
  for target2 in "${ok_targets[@]}"; do
    local tries=0
    while [ "$tries" -lt 30 ]; do
      _bkp_exists "$target2" && break
      tries=$((tries + 1)); sleep 2
    done
    if [ "$tries" -ge 30 ]; then
      _progress fail "$target2: did not appear within 60s${jobid:+ (job $jobid)}"
      continue
    fi
    done_ok+=("$target2")
  done

  # compare what we can see: attributes and, for PO, the member count
  local n_fail=0
  for i in "${!ok_sources[@]}"; do
    src2="${ok_sources[$i]}"; target2="${ok_targets[$i]}"
    this_ok=true
    local src_attrs tgt_attrs src_n tgt_n
    src_attrs=$(_bkp_attrs "$src2") || this_ok=false
    tgt_attrs=$(_bkp_attrs "$target2") || this_ok=false
    if [ "$this_ok" = true ]; then
      local sf tsf
      sf=$(printf '%s' "$src_attrs" | awk '{print $1, $3}')
      tsf=$(printf '%s' "$tgt_attrs" | awk '{print $1, $3}')
      [ "$sf" = "$tsf" ] || this_ok=false
    fi
    if [ "$this_ok" = true ] && printf '%s' "$src_attrs" | awk '{print $4}' | grep -q '^PO'; then
      src_n=$(_bkp_member_count "$src2")
      tgt_n=$(_bkp_member_count "$target2")
      [ "$src_n" = "$tgt_n" ] || this_ok=false
    fi
    if [ "$this_ok" = true ]; then
      _progress ok "$src2 -> $target2"
      n_ok=$((n_ok + 1))
      mirror_backup_record "$src2" "$target2" "${jobid:-}" true
    else
      _progress fail "$src2 -> $target2: the copy does not match (job ${jobid:-?})"
      n_fail=$((n_fail + 1))
      mirror_backup_record "$src2" "$target2" "${jobid:-}" false
    fi
  done

  [ "$n_skip" -gt 0 ] && rc=7
  [ "$n_fail" -gt 0 ] && rc=7

  if [ "$JSON" = 1 ]; then
    printf '{"job":"%s","submitted":%s,"ok":%s,"failed":%s,"skipped":[' \
      "$(jesc "$jobid")" "$(wc -l < "$work" | tr -d ' ')" "$n_ok" "$n_fail"
    local first=1 id reason
    while IFS=$'\t' read -r id reason; do
      [ -n "$id" ] || continue
      [ $first -eq 1 ] || printf ','; first=0
      printf '{"id":"%s","reason":"%s"}' "$(jesc "$id")" "$(jesc "$reason")"
    done < "$skipped"
    printf ']}\n'
  else
    printf 'backup: %s ok, %s failed, %s skipped%s\n' \
      "$n_ok" "$n_fail" "$n_skip" "${jobid:+ (job $jobid)}"
    while IFS=$'\t' read -r id reason; do
      [ -n "$id" ] && printf '  skipped %s: %s\n' "$id" "$reason" >&2
    done < "$skipped"
  fi
  rm -f "$work" "$skipped"
  return "$rc"
}
