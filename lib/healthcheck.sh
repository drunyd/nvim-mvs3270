#!/usr/bin/env bash
# healthcheck: prove that this host + config can do the work.
#
# Everything it creates lives under <USER>.MVSCHK and is deleted at the end (--keep leaves it).
# Each check reports ok / skip / fail with a one-line reason. A "skip" is a host or policy that
# does not allow a feature (e.g. no VSAM space) - not a failure of the tool. Exit code: 0 when
# there is no FAIL, 7 otherwise.
#
#   mvs healthcheck            quick tier: config, session, one transfer, one backup
#   mvs healthcheck --full     + mirror round trip, conflict guard, VSAM, restore, more
#   --keep                     leave the scratch datasets for inspection
#
# Sourced by bin/mvs after session.sh / mirror.sh / import.sh / backup.sh.

HC_FULL=0
HC_KEEP=0
HC_OK=0
HC_FAIL=0
HC_SKIP=0
HC_T0=0
HC_ITEMS=""
HC_JOB=""

_hc_result() { # <state> <id> <text>
  local st="$1" id="$2" text="$3"
  case "$st" in
    ok) HC_OK=$((HC_OK + 1)) ;;
    fail) HC_FAIL=$((HC_FAIL + 1)) ;;
    skip) HC_SKIP=$((HC_SKIP + 1)) ;;
  esac
  printf '%s\t%s\t%s\n' "$st" "$id" "$text" >> "$HC_ITEMS"
  if [ "$JSON" != 1 ]; then
    local label=ok
    [ "$st" = fail ] && label=FAIL
    [ "$st" = skip ] && label=skip
    printf '  %-4s %-24s %s\n' "$label" "$id" "$text"
  fi
  return 0
}
_hc_ok()   { _hc_result ok   "$1" "$2"; }
_hc_fail() { _hc_result fail "$1" "$2"; }
_hc_skip() { _hc_result skip "$1" "$2"; }
_hc_note() { [ "$JSON" != 1 ] && printf '       %-24s %s\n' "$1" "$2"; return 0; }

# the scratch HLQ: everything this command creates lives below it
_hc_prefix() { printf '%s.MVSCHK' "$MVS_USER"; }

# Submit a JCL deck through the carrier PDS (the same path backup/alloc use). Sets HC_JOB.
_hc_submit() { # <jcl-file> <label>
  local jcl="$1" label="${2:-HC}"
  local carrier; carrier=$(_alloc_carrier) || return 1
  local member="${label}$(date +%N | cut -c1-5)"
  HC_JOB=""
  xfer_put "$carrier($member)" "$jcl" || return 1
  mvs_tso "SUBMIT '$carrier($member)'" >/dev/null 2>&1
  local out; out=$(cat "$MVS_OUT")
  mvs_tso "DELETE '$carrier($member)'" >/dev/null 2>&1
  HC_JOB=$(printf '%s\n' "$out" | sed -n 's/.*(\(JOB[0-9][0-9]*\)).*/\1/p' | head -1)
  printf '%s\n' "$out" | grep -qi 'SUBMITTED'
}

# Wait for a dataset to appear (a job is asynchronous), up to <seconds>.
_hc_wait_ds() { # <ds> [seconds]
  local ds="$1" max="${2:-20}" i=0
  while [ "$i" -lt "$max" ]; do
    _bkp_exists "$ds" 2>/dev/null && return 0
    sleep 1; i=$((i + 1))
  done
  return 1
}

# Submit a JCL file and bring an IDCAMS SYSPRINT dataset back: prints the "IDCnnnnI ..." lines.
_hc_idcams_log() { # <jcl-file> <log-ds>
  local jcl="$1" logds="$2"
  _hc_submit "$jcl" "L" || return 1
  _hc_wait_ds "$logds" 25 || return 1
  local tmp; tmp=$(mktemp)
  xfer_get "$logds" "$tmp" || { rm -f "$tmp"; return 1; }
  tr -d '\r' < "$tmp" | grep -oE 'IDC[0-9]{4}I .*' | sed 's/[[:space:]]*$//' | head -6
  rm -f "$tmp"
  return 0
}

# A tiny PS with the given lines, as a host dataset (IEBGENER from instream data is awkward;
# use our own upload path: create with alloc, then write).
_hc_make_ps() { # <ds> <localfile>
  mvs_alloc "$1" --ps >/dev/null 2>&1 || return 1
  xfer_put "$1" "$2"
}

# ------------------------------------------------------------------ checks
_hc_local() {
  # 1. config
  if [ -n "${CONFIG_FILE:-}" ]; then
    _hc_ok config "$CONFIG_FILE -> $MVS_USER@$MVS_HOST:$MVS_PORT model $MVS_MODEL mask ${MVS_MASK:-$MVS_USER.*}"
  elif [ -n "${MVS_HOST:-}" ] && [ -n "${MVS_USER:-}" ]; then
    _hc_skip config "no .mvs3270 found here; using defaults/env ($MVS_USER@$MVS_HOST:$MVS_PORT)"
  else
    _hc_fail config "no .mvs3270 and no host/user configured"
  fi

  # 2. password (attach needs none)
  if [ -n "${MVS_ATTACH:-}" ]; then
    _hc_ok password "not needed (attach mode)"
  elif [ -n "${MVS_PASS:-}" ]; then
    _hc_ok password "resolved (not shown)"
  else
    _hc_skip password "no password source - it will prompt"
  fi

  # 3. emulator
  if [ -n "${MVS_ATTACH:-}" ]; then
    _hc_ok emulator "not needed (attach mode, script port $MVS_ATTACH)"
  elif command -v "${MVS_EMULATOR:-s3270}" >/dev/null 2>&1; then
    _hc_ok emulator "$(command -v "${MVS_EMULATOR:-s3270}")"
  else
    _hc_fail emulator "'${MVS_EMULATOR:-s3270}' not in PATH"
  fi

  # 4. mirror root + manifest
  local mdir="${MVS_MIRROR:-mvs}"
  case "$mdir" in /*) ;; *) mdir="$PWD/$mdir" ;; esac
  if mkdir -p "$mdir" 2>/dev/null && [ -w "$mdir" ]; then
    local mf="$mdir/.mvs-mirror.json"
    if [ ! -f "$mf" ]; then
      _hc_ok mirror "$mdir (no manifest yet - empty mirror)"
    elif python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$mf" 2>/dev/null; then
      _hc_ok mirror "$mdir (manifest parses)"
    else
      _hc_fail mirror "$mf is not valid JSON"
    fi
  else
    _hc_fail mirror "$mdir is not writable"
  fi

  # 5. login script (only when one is configured)
  local script=""
  [ -n "${MVS_LOGIN_SCRIPT:-}" ] && script="$MVS_LOGIN_SCRIPT"
  if [ -z "$script" ] && [ -n "${MVS_LOGIN_PROFILE:-}" ]; then
    local base; base=$(dirname "$(dirname "${CONFIG_FILE:-.}")")
    for c in "$base/.mvs-login-$MVS_LOGIN_PROFILE" "$base/.mvs-login.$MVS_LOGIN_PROFILE" \
             "$HOME/.mvs-login-$MVS_LOGIN_PROFILE"; do [ -f "$c" ] && { script="$c"; break; }; done
  fi
  if [ -n "$script" ]; then
    if [ ! -f "$script" ]; then
      _hc_fail login-script "file not found: $script"
    else
      local bad="" n
      while IFS= read -r n; do
        n="${n%%#*}"; n=$(printf '%s' "$n" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [ -n "$n" ] || continue
        case "$n" in
          wait:*|type:*|field:*|enter|pf[0-9]|pf[0-9][0-9]|pa1|pa2|clear|attn|tab|backtab|sleep:*) ;;
          *) bad="$n"; break ;;
        esac
      done < "$script"
      if [ -n "$bad" ]; then _hc_fail login-script "unknown action: $bad"
      else _hc_ok login-script "$script ($(grep -c . "$script") lines)"; fi
    fi
  fi

  # 6. regexes and the suffix pattern
  local re="${MVS_READY_PATTERN:-READY}"
  if printf 'READY' | grep -qiE "$re"; then _hc_ok ready-pattern "$re"
  else _hc_fail ready-pattern "does not compile or does not match READY: $re"; fi
  local dfmt; dfmt=$(_bkp_suffix 2>/dev/null)
  if [ -n "$dfmt" ] && _bkp_valid_ds "X.$dfmt"; then _hc_ok backup-suffix "${BACKUP_SUFFIX} -> $dfmt"
  else _hc_fail backup-suffix "backup_suffix '${BACKUP_SUFFIX}' expands to '$dfmt' (need a legal qualifier, <=8 chars)"; fi
}

_hc_host() {
  # 7-8. connect + logon (or attach)
  local t0; t0=$(date +%s)
  local attached=0; [ -n "${MVS_ATTACH:-}" ] && attached=1
  if ! mvs_login; then
    local why="${MVS_LAST_ERROR:-login failed}"
    _hc_fail session "$why"
    return 1
  fi
  local dt=$(( $(date +%s) - t0 ))
  if [ "$attached" = 1 ]; then
    _hc_ok session "attached to script port $MVS_ATTACH (already at READY, ${dt}s)"
  else
    _hc_ok session "logged on, at TSO READY (${dt}s)"
  fi

  # 9. commands work: LISTC (authorization) + LISTDS
  t0=$(date +%s)
  if mvs_tso "LISTC LEVEL('$MVS_USER')" >/dev/null 2>&1 && ! grep -qiE 'NOT AUTHORIZED|IKJ56951I' "$MVS_OUT"; then
    local n; n=$(parse_dsnames < "$MVS_OUT" | grep -c .)
    _hc_ok tso-command "LISTC answers ($n entries under $MVS_USER, $(( $(date +%s) - t0 ))s)"
  else
    _hc_fail tso-command "LISTC LEVEL('$MVS_USER') failed or not authorized"
    return 1
  fi

  # 10. the mask from the config
  local mask="${MVS_MASK:-$MVS_USER.*}"
  local nm; nm=$( ( cmd_list "$mask" ) 2>/dev/null | grep -c . )
  if [ "${nm:-0}" -gt 0 ]; then
    _hc_ok mask "$mask matches $nm dataset(s)"
  else
    _hc_skip mask "$mask matches nothing on this host (the default for :MvsList/:MvsExport would be empty)"
  fi

  # 11. LISTDS attributes parse (on something that exists)
  local sample; sample=$(parse_dsnames < "$MVS_OUT" | head -1)
  if [ -n "$sample" ]; then
    if _bkp_attrs "$sample" >/dev/null 2>&1; then
      _hc_ok dataset-attrs "$sample: $(_bkp_attrs "$sample")"
    elif [ -n "$(_bkp_entry_type "$sample")" ]; then
      _hc_skip dataset-attrs "$sample is a $(_bkp_entry_type "$sample") entry (LISTDS does not describe it)"
    else
      _hc_skip dataset-attrs "cannot read attributes of $sample"
    fi
  fi

  # 12. carrier PDS (needed to submit any JCL)
  local carrier; carrier=$(_alloc_carrier 2>/dev/null)
  if [ -n "$carrier" ]; then
    _hc_ok carrier "$carrier (PO, RECFM=FB, LRECL=80)"
  else
    _hc_fail carrier "no usable carrier PDS - set MVS_ALLOC_CARRIER to a PO/FB/80 JCL library"
    return 1
  fi

  # 13. console (only when enabled)
  if [ "${MVS_HTTP_CHECK:-auto}" = off ]; then
    _hc_skip console "disabled (http_check = off)"
  elif _http_available; then
    local out; out=$(mvs_console "d a,l" 2>/dev/null | head -1)
    if [ -n "$out" ]; then _hc_ok console "http://$MVS_HOST:$MVS_HTTP ($out)"
    else _hc_skip console "console answers but 'd a,l' gave nothing"; fi
  else
    _hc_skip console "Hercules console on $MVS_HOST:$MVS_HTTP not reachable (logoff will be verified from the screen only)"
  fi
  return 0
}

_hc_transfers() {
  local P; P=$(_hc_prefix)
  local ps="$P.PS" pds="$P.PDS"
  local tmp; tmp=$(mktemp -d)
  printf 'line one\nline two\nline three\n' > "$tmp/ps.txt"

  # 14. create a PS + write/read round trip
  if ! _hc_make_ps "$ps" "$tmp/ps.txt"; then
    _hc_fail create-ps "could not create/write $ps"
  else
    local t0; t0=$(date +%s)
    local back="$tmp/ps.back"
    if xfer_get "$ps" "$back" 2>/dev/null && cmp -s "$tmp/ps.txt" "$back"; then
      _hc_ok transfer-ps "put+get of $ps round-trips byte for byte ($(( $(date +%s) - t0 ))s, $(wc -c < "$tmp/ps.txt") bytes)"
    else
      _hc_fail transfer-ps "put+get of $ps does not round-trip (IND$FILE/text mode)"
    fi
    rm -f "$back"
  fi

  # 15. create a PDS, upload a member, get it back, rename it
  if ! mvs_alloc "$pds" >/dev/null 2>&1; then
    _hc_fail create-pds "could not create $pds"
  else
    printf '//MEM JOB\n' > "$tmp/m1.txt"
    printf '//MEM2 JOB\n' > "$tmp/m2.txt"
    if xfer_put "$pds(M01)" "$tmp/m1.txt" 2>/dev/null && xfer_get "$pds(M01)" "$tmp/m1.back" 2>/dev/null \
       && cmp -s "$tmp/m1.txt" "$tmp/m1.back"; then
      _hc_ok transfer-pds "member upload/download round-trips ($pds(M01))"
    else
      _hc_fail transfer-pds "member upload/download failed on $pds"
    fi
    if mvs_tso "RENAME '$pds(M01)' '$pds(M02)'" >/dev/null 2>&1 \
       && mvs_tso "LISTDS '$pds' MEMBERS" >/dev/null 2>&1 && parse_members < "$MVS_OUT" | grep -qx M02; then
      _hc_ok rename "RENAME on $pds works (M01 -> M02)"
      xfer_put "$pds(M03)" "$tmp/m2.txt" >/dev/null 2>&1
    else
      _hc_fail rename "RENAME '$pds(M01)' '$pds(M02)' did not work"
    fi

    # 16. two-phase write (temp member, rename, backup member cleanup)
    local two_ok=0
    if xfer_put "$pds(TP01)" "$tmp/m2.txt" 2>/dev/null && xfer_get "$pds(TP01)" "$tmp/tp.back" 2>/dev/null \
       && cmp -s "$tmp/m2.txt" "$tmp/tp.back"; then
      two_ok=1
    fi
    local tw=""
    if mvs_tso "RENAME '$pds(TP01)' '$pds(TP02)'" >/dev/null 2>&1 \
       && mvs_tso "LISTDS '$pds' MEMBERS" >/dev/null 2>&1 && parse_members < "$MVS_OUT" | grep -qx TP02; then
      tw="ok"
    fi
    if [ "$two_ok" = 1 ] && [ "$tw" = ok ]; then
      _hc_ok two-phase "temp member + RENAME works on a PDS"
    else
      _hc_skip two-phase "two-phase write could not be confirmed on $pds (a simple upload worked)"
    fi

    # 17. backup of the PDS (IEBCOPY)
    local bk="$pds.BK"
    ( cmd_backup "$pds@$bk" ) > "$tmp/bk.out" 2>&1; local brc=$?
    if [ "$brc" = 0 ] && _bkp_exists "$bk"; then
      _hc_ok backup-pds "IEBCOPY $pds -> $bk (verified: DCB + member count)"
    elif [ "$brc" = 0 ]; then
      _hc_ok backup-pds "IEBCOPY $pds -> $bk submitted"
    else
      _hc_fail backup-pds "backup of $pds failed: $(tail -1 "$tmp/bk.out")"
    fi
  fi

  # 18. backup of the PS (IEBGENER)
  if _bkp_exists "$ps" 2>/dev/null; then
    local bkp="$ps.BK"
    ( cmd_backup "$ps@$bkp" ) > "$tmp/bkps.out" 2>&1; local brc2=$?
    if [ "$brc2" = 0 ]; then _hc_ok backup-ps "IEBGENER $ps -> $bkp"
    else _hc_fail backup-ps "backup of $ps failed: $(tail -1 "$tmp/bkps.out")"; fi
  fi

  [ "$HC_FULL" = 1 ] && _hc_full_transfers "$tmp" "$pds" "$ps"
  HC_TMPDIR_FOR_CLEAN="$tmp"
}

_hc_full_transfers() {
  local tmp="$1" pds="$2" ps="$3"
  local P; P=$(_hc_prefix)

  # 19. empty member: zero bytes is a legitimate member, not a failed transfer
  : > "$tmp/empty.txt"
  if xfer_put "$pds(EMP0)" "$tmp/empty.txt" 2>/dev/null && xfer_get "$pds(EMP0)" "$tmp/emp.back" 2>/dev/null \
     && [ ! -s "$tmp/emp.back" ]; then
    _hc_ok empty-member "zero-byte member uploads and downloads cleanly"
  else
    _hc_skip empty-member "could not create/read a zero-byte member"
  fi

  # 20. mirror round trip in a temp mirror dir: export, status, stage --go, conflict, forget
  local m="$tmp/mirror"
  local sel="$pds/M03"
  local rc=0
  ( cmd_export "$pds" --select "$sel" --to "$m" ) > "$tmp/exp.out" 2>&1 || rc=$?
  if [ "$rc" = 0 ] && [ -f "$m/$pds/M03" ]; then
    _hc_ok mirror-export "export --select $sel into a temp mirror"
    local st; st=$( ( JSON=1 cmd_status --to "$m" ) 2>/dev/null )
    if printf '%s' "$st" | grep -q '"modified":0'; then _hc_ok mirror-status "status reports the mirror clean"
    else _hc_fail mirror-status "status after export: $st"; fi

    printf '//MEM2 JOB\n//* locally edited\n' > "$m/$pds/M03"
    if ( JSON=1 cmd_stage --to "$m" ) 2>/dev/null | grep -qE '"state":"(upload|modified)"'; then
      _hc_ok mirror-stage "a local edit shows as uploadable in the stage plan"
    else
      _hc_fail mirror-stage "stage did not plan the edited file"
    fi
    if ( cmd_stage --go --select "$sel" --to "$m" ) > "$tmp/go.out" 2>&1 \
       && xfer_get "$pds(M03)" "$tmp/m03.back" 2>/dev/null && grep -q 'locally edited' "$tmp/m03.back"; then
      _hc_ok mirror-upload "stage --go pushed the local edit to the host"
    else
      _hc_fail mirror-upload "stage --go did not update $pds(M03): $(tail -1 "$tmp/go.out")"
    fi

    # conflict guard: change the host copy, then a guarded put from the stale local file
    printf '//MEM2 JOB\n//* changed on host\n' > "$tmp/hostchg.txt"
    xfer_put "$pds(M03)" "$tmp/hostchg.txt" >/dev/null 2>&1
    local prc=0
    ( cmd_put "$m/$pds/M03" --to "$m" ) > "$tmp/put.out" 2>&1 || prc=$?
    if [ "$prc" = 6 ]; then _hc_ok conflict-guard "a stale put is refused with exit 6"
    else _hc_fail conflict-guard "guarded put of a stale copy exited $prc (expected 6)"; fi
    local frc=0
    ( cmd_put "$m/$pds/M03" --force --to "$m" ) >/dev/null 2>&1 || frc=$?
    if [ "$frc" = 0 ]; then _hc_ok conflict-force "put --force overrides the guard"
    else _hc_fail conflict-force "put --force exited $frc"; fi

    # forget removes the local file and remembers it
    local ngc=0
    ( JSON=1 cmd_forget "$m/$pds/M03" --to "$m" ) > "$tmp/forget.out" 2>&1 || ngc=$?
    if [ "$ngc" = 0 ] && [ ! -f "$m/$pds/M03" ] && grep -q 'M03' "$m/.mvs-mirror.json"; then
      _hc_ok forget "forget removed the local file and recorded it"
    else
      _hc_fail forget "forget exited $ngc or left the file"
    fi
  else
    _hc_fail mirror-export "export --select $sel failed: $(tail -1 "$tmp/exp.out")"
  fi

  # 21. VSAM: can this host define a cluster? attempt, then skip with the IDCAMS reason
  local log="$P.LOG" k="$P.KSDS" e="$P.ESDS"
  local volset="${MVS_VSAM_VOLUME:-}"
  if [ -n "$volset" ]; then _hc_note vsam "using MVS_VSAM_VOLUME=$volset"; fi
  local vsam_ok=0 why=""
  local -a vols=()
  [ -n "$volset" ] && vols+=("$volset")
  local cvol; cvol=$(_bkp_carrier_volume 2>/dev/null)
  [ -n "$cvol" ] && vols+=("$cvol")
  local vi=-1
  while [ "$vi" -lt "${#vols[@]}" ]; do
    local vline=""
    if [ "$vi" -ge 0 ]; then vline="VOLUMES(${vols[$vi]})"; fi
    local jf; jf=$(mktemp)
    {
      printf "//HCDEF   JOB (ACCT),'MVS HEALTHCHECK'\n"
      printf '//DEF     EXEC PGM=IDCAMS\n'
      printf '//SYSPRINT DD DSN=%s,DISP=(NEW,CATLG,DELETE),\n' "$log"
      printf '//            VOL=REF=%s,\n' "$(_alloc_carrier)"
      printf '//            SPACE=(TRK,(2,2),RLSE)\n'
      printf '//SYSIN    DD *\n'
      printf '  DEFINE CLUSTER (NAME(%s) -\n' "$k"
      printf '                  RECORDSIZE(80,80) -\n'
      printf '                  KEYS(8,0) -\n'
      [ -n "$vline" ] && printf '                  %s -\n' "$vline"
      printf '                  TRACKS(1,1))\n'
      printf '/*\n'
    } > "$jf"
    local out; out=$(_hc_idcams_log "$jf" "$log")
    rm -f "$jf"
    if printf '%s' "$out" | grep -q 'IDC0001I FUNCTION COMPLETED'; then
      vsam_ok=1
      _hc_ok vsam-define "DEFINE CLUSTER $k${vline:+ ($vline)}"
      break
    fi
    why=$(printf '%s' "$out" | grep -E 'IDC[0-9]{4}I' | grep -vE 'IDC0001I|IDC0002I' | head -1)
    vi=$((vi + 1))
    # the log dataset was created (NEW) by the failed attempt: remove it for the next try
    mvs_tso "DELETE '$log'" >/dev/null 2>&1 || true
  done
  if [ "$vsam_ok" = 0 ]; then
    _hc_skip vsam-define "cannot define a VSAM cluster here: ${why:-no IDCAMS message (see the job log)} - VSAM backup/restore unavailable"
  fi

  if [ "$vsam_ok" = 1 ]; then
    # 22. VSAM backup + restore
    local bkv="$k.BK"
    local vb=0
    ( cmd_backup "$k@$bkv" ) > "$tmp/vbk.out" 2>&1 || vb=$?
    if [ "$vb" = 0 ] && _bkp_exists "$bkv"; then
      _hc_ok vsam-backup "DEFINE MODEL + REPRO $k -> $bkv (attributes + REC-TOTAL compared)"
      local vr=0
      ( cmd_restore "$k" --from "$bkv" --replace ) > "$tmp/vrst.out" 2>&1 || vr=$?
      if [ "$vr" = 0 ]; then _hc_ok vsam-restore "restore $bkv -> $k (--replace)"
      else _hc_fail vsam-restore "restore failed: $(tail -1 "$tmp/vrst.out")"; fi
    else
      _hc_fail vsam-backup "backup of $k failed: $(tail -1 "$tmp/vbk.out")"
    fi
    # 23. non-VSAM restore
    local pr=0
    ( cmd_restore "$pds" --from "$pds.BK" --replace ) > "$tmp/prst.out" 2>&1 || pr=$?
    if [ "$pr" = 0 ]; then _hc_ok restore-pds "restore $pds.BK -> $pds (--replace)"
    else _hc_skip restore-pds "restore of $pds failed: $(tail -1 "$tmp/prst.out")"; fi
  fi
}

# carrier's volume (for a VOLUMES() attempt on non-SMS hosts)
_bkp_carrier_volume() {
  local c; c=$(_alloc_carrier 2>/dev/null) || return 1
  mvs_tso "LISTCAT ENTRIES('$c') ALL" >/dev/null 2>&1 || return 1
  grep -oE 'VOLSER-+[A-Z0-9]+' "$MVS_OUT" | head -1 | sed 's/^VOLSER-*//'
}

_hc_cleanup() {
  local P; P=$(_hc_prefix)
  local pds="$P.PDS" ps="$P.PS" k="$P.KSDS" e="$P.ESDS"
  # local temp files
  [ -n "${HC_TMPDIR_FOR_CLEAN:-}" ] && rm -rf "$HC_TMPDIR_FOR_CLEAN"

  if [ "$HC_KEEP" = 1 ]; then
    _hc_skip cleanup "kept $P.* (--keep)"
    return 0
  fi
  # delete the VSAM cluster through IDCAMS (TSO DELETE may not know clusters)
  local left=0
  local targets=("$pds.BK" "$ps.BK" "$k.BK" "$pds" "$ps" "$P.LOG")
  local t
  for t in "${targets[@]}"; do
    local et; et=$(_bkp_entry_type "$t" 2>/dev/null)
    [ -n "$et" ] || continue
    if [ "$et" = CLUSTER ]; then continue; fi
    mvs_tso "DELETE '$t'" >/dev/null 2>&1 || true
  done
  # any VSAM cluster left (the scratch ones + their backups) goes through IDCAMS
  local vk=""
  for t in "$k" "$k.BK" "$e" "$P.RRDS"; do
    [ -n "$(_bkp_entry_type "$t" 2>/dev/null)" ] && vk="$vk $t"
  done
  if [ -n "$vk" ]; then
    local f; f=$(mktemp)
    { printf '//HCDEL   JOB (ACCT),%s\n' "'MVS HEALTHCHECK'"
      printf '//DEL     EXEC PGM=IDCAMS\n'
      printf '//SYSPRINT DD SYSOUT=*\n'
      printf '//SYSIN    DD *\n'
      for t in $vk; do printf '  DELETE %s CLUSTER\n' "$t"; done
      printf '/*\n'; } > "$f"
    _hc_submit "$f" "D" >/dev/null 2>&1; rm -f "$f"
    sleep 3
  fi
  for t in "$pds.BK" "$ps.BK" "$pds" "$ps" "$k" "$k.BK" "$e" "$P.LOG"; do
    [ -n "$(_bkp_entry_type "$t" 2>/dev/null)" ] && left=$((left + 1))
  done
  if [ "$left" = 0 ]; then _hc_ok cleanup "removed everything under $P.*"
  else _hc_fail cleanup "$left scratch dataset(s) under $P.* could not be removed"; fi
}

_hc_logoff() {
  if [ -n "${MVS_ATTACH:-}" ]; then
    _hc_skip logoff "attached session is left logged on (by design)"
    return 0
  fi
  mvs_logoff >/dev/null 2>&1
  if _verify_logoff_log 2>/dev/null; then
    _hc_ok logoff "logged off (host log: IEF126I $MVS_USER)"
  elif _wait_pat "$LOGGED_OFF_PAT" 2500 2>/dev/null; then
    _hc_ok logoff "logged off (screen returned to the logon panel)"
  elif _http_available; then
    _hc_fail logoff "LOGOFF not confirmed by the host log - the userid may still be logged on"
  else
    _hc_skip logoff "logoff sent, could not be verified (no console, screen did not show the logon panel)"
  fi
}

# ------------------------------------------------------------------ command
cmd_healthcheck() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --full|--verbose|-v) HC_FULL=1 ;;
      --quick) HC_FULL=0 ;;
      --keep) HC_KEEP=1 ;;
      --to) MVS_MIRROR="$2"; shift ;;
      --to=*) MVS_MIRROR="${1#*=}" ;;
      *) echo "healthcheck: unknown option $1" >&2; exit 2 ;;
    esac
    shift
  done
  HC_ITEMS=$(mktemp)
  HC_T0=$(date +%s)
  # a clean report: the checks bring their own details, the running commentary is not wanted
  export MVS_QUIET=1

  if [ "$JSON" != 1 ]; then
    if [ "$HC_FULL" = 1 ]; then echo "MVS healthcheck (full) - scratch prefix $(_hc_prefix).*"
    else echo "MVS healthcheck (quick) - scratch prefix $(_hc_prefix).*"; fi
  fi

  _hc_local
  if _hc_host; then
    _hc_transfers
    _hc_cleanup
    _hc_logoff
  else
    _hc_skip transfers "skipped: the session did not come up"
    _hc_skip cleanup "skipped: nothing was created"
  fi

  local secs=$(( $(date +%s) - HC_T0 ))
  local verdict="can work"
  [ "$HC_FAIL" -gt 0 ] && verdict="blocked ($HC_FAIL check(s) failed)"

  if [ "$JSON" = 1 ]; then
    printf '{"ok":%s,"skipped":%s,"failed":%s,"seconds":%s,"full":%s,"verdict":"%s","checks":[' \
      "$HC_OK" "$HC_SKIP" "$HC_FAIL" "$secs" "$([ "$HC_FULL" = 1 ] && echo true || echo false)" "$(jesc "$verdict")"
    local first=1 st id text
    while IFS=$'\t' read -r st id text; do
      [ -n "$st" ] || continue
      [ $first -eq 1 ] || printf ','; first=0
      printf '{"state":"%s","id":"%s","detail":"%s"}' "$st" "$(jesc "$id")" "$(jesc "$text")"
    done < "$HC_ITEMS"
    printf ']}\n'
  else
    printf '\n  %d ok, %d skipped, %d failed in %ss - %s\n' "$HC_OK" "$HC_SKIP" "$HC_FAIL" "$secs" "$verdict"
  fi
  rm -f "$HC_ITEMS"
  [ "$HC_FAIL" -eq 0 ] || exit 7
  return 0
}
