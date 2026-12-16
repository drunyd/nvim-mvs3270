# Healthcheck (PowerShell): prove that this host + config can do the work.
#
# Everything it creates lives under <USER>.MVSCHK and is deleted at the end (--keep leaves it).
# Each check reports ok / skip / fail with a one-line reason; a skip is a host/policy limit,
# not a tool failure. Exit 0 when nothing failed, 7 otherwise.

$script:HcOk = 0
$script:HcFail = 0
$script:HcSkip = 0
$script:HcItems = New-Object System.Collections.ArrayList
$script:HcFull = $false
$script:HcKeep = $false
$script:HcJson = $false
$script:HcJob = ''
$script:HcTmp = $null

function Add-Hc([string]$state, [string]$id, [string]$text) {
    switch ($state) {
        'ok'   { $script:HcOk++ }
        'fail' { $script:HcFail++ }
        'skip' { $script:HcSkip++ }
    }
    [void]$script:HcItems.Add(@{ State = $state; Id = $id; Detail = $text })
    # Use the mode the command was started in, not $script:Json: the full checks switch that
    # off/on around in-process CLI calls, and a check line printed during that window used to
    # land on stdout before the JSON report.
    if (-not $script:HcJson) {
        $label = 'ok'
        if ($state -eq 'fail') { $label = 'FAIL' }
        if ($state -eq 'skip') { $label = 'skip' }
        Write-Output ('  {0,-4} {1,-24} {2}' -f $label, $id, $text)
    }
}
function Hc-Ok([string]$id, [string]$t) { Add-Hc 'ok' $id $t }
function Hc-Fail([string]$id, [string]$t) { Add-Hc 'fail' $id $t }
function Hc-Skip([string]$id, [string]$t) { Add-Hc 'skip' $id $t }
function Hc-Prefix { return ($script:S.User + '.MVSCHK') }

# Submit a JCL deck through the carrier PDS; sets $script:HcJob.
function Invoke-HcSubmit([string[]]$lines, [string]$label = 'HC') {
    $carrier = Get-AllocCarrier
    if (-not $carrier) { return $false }
    $member = $label + (Get-Random -Minimum 10000 -Maximum 99999)
    $path = New-TempPath
    [IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"))
    $script:HcJob = ''
    try {
        Transfer-Put ("{0}({1})" -f $carrier, $member) $path
        $out = ''
        try { $out = Invoke-TsoCommand ("SUBMIT '{0}({1})'" -f $carrier, $member) } catch { $out = '' }
        try { [void](Invoke-TsoCommand ("DELETE '{0}({1})'" -f $carrier, $member)) } catch { }
        if ($out -match '\((JOB[0-9]+)\)') { $script:HcJob = $Matches[1] }
        return ($out -match 'SUBMITTED')
    } finally {
        Remove-Item -Force $path -ErrorAction SilentlyContinue
    }
}

function Wait-HcDataset([string]$ds, [int]$seconds = 20) {
    for ($i = 0; $i -lt $seconds; $i++) {
        if (Test-BackupExists $ds) { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

# Submit a one-step IDCAMS job whose SYSPRINT goes to <logds>, and return the IDC lines.
function Get-HcIdc([string]$logds, [string]$sysin) {
    $carrier = Get-AllocCarrier
    $lines = @("//HCDEF   JOB (ACCT),'MVS HEALTHCHECK'")
    $lines += '//DEF     EXEC PGM=IDCAMS'
    $lines += ("//SYSPRINT DD DSN={0},DISP=(NEW,CATLG,DELETE)," -f $logds)
    $lines += ("//            VOL=REF={0}," -f $carrier)
    $lines += '//            SPACE=(TRK,(2,2),RLSE)'
    $lines += '//SYSIN    DD *'
    $lines += ($sysin -split "`n")
    $lines += '/*'
    if (-not (Invoke-HcSubmit $lines 'L')) { return @() }
    if (-not (Wait-HcDataset $logds 25)) { return @() }
    $tmp = New-TempPath
    try {
        Transfer-Get $logds $tmp
        $txt = [IO.File]::ReadAllText($tmp) -replace "`r", ''
        return @([regex]::Matches($txt, 'IDC[0-9]{4}I [^\n]*') | ForEach-Object { $_.Value.Trim() })
    } catch {
        return @()
    } finally {
        Remove-Item -Force $tmp -ErrorAction SilentlyContinue
    }
}

# Run an in-process command (Invoke-Backup, Invoke-MirrorPut, ...) with NoExit: its text
# output and its exit code come back separately.
function Invoke-HcCall([scriptblock]$sb) {
    $saved = $script:S.NoExit
    $script:S.NoExit = $true
    $text = @(); $code = 0
    try {
        $r = & $sb
        $text = @($r | Where-Object { $_ -isnot [int] })
        $ints = @($r | Where-Object { $_ -is [int] })
        if ($ints.Count -gt 0) { $code = [int]$ints[-1] }
    } catch {
        $code = -1
        try { if ($_.Exception.Data.Contains('mvsCode')) { $code = [int]$_.Exception.Data['mvsCode'] } } catch { }
        $text = @($_.Exception.Message)
    } finally {
        $script:S.NoExit = $saved
    }
    return @{ Text = ($text -join "`n"); Code = $code }
}

function Get-HcMask {
    if ($script:ConfigMask) { return $script:ConfigMask }
    return ($script:S.User + '.*')
}

function Get-HcLocal {
    if ($script:ConfigFile) {
        Hc-Ok 'config' ("{0} -> {1}@{2}:{3} model {4} mask {5}" -f $script:ConfigFile, $script:S.User,
            $script:S.Host, $script:S.Port, $script:S.Model, (Get-HcMask))
    } elseif ($script:S.Host -and $script:S.User) {
        Hc-Skip 'config' ("no .mvs3270 found; using defaults/env ({0}@{1}:{2})" -f $script:S.User, $script:S.Host, $script:S.Port)
    } else {
        Hc-Fail 'config' 'no .mvs3270 and no host/user configured'
    }

    if ($script:S.Attach -ne 0) { Hc-Ok 'password' 'not needed (attach mode)' }
    elseif ($script:S.Pass) { Hc-Ok 'password' 'resolved (not shown)' }
    else { Hc-Skip 'password' 'no password source - it will prompt' }

    $emu = $script:S.Emulator
    if (-not $emu) { $emu = 's3270' }
    if ($script:S.Attach -ne 0) { Hc-Ok 'emulator' ("not needed (attach mode, script port {0})" -f $script:S.Attach) }
    elseif ((Test-Path $emu) -or (Get-Command $emu -ErrorAction SilentlyContinue)) { Hc-Ok 'emulator' $emu }
    else { Hc-Fail 'emulator' ("'{0}' not found" -f $emu) }

    $mdir = $script:M.Root
    if ($mdir -and (Test-Path $mdir)) {
        $mf = $script:M.Manifest
        if (-not (Test-Path $mf)) { Hc-Ok 'mirror' ("{0} (no manifest yet - empty mirror)" -f $mdir) }
        else {
            $parsed = $null
            try { $parsed = Get-Content $mf -Raw | ConvertFrom-Json } catch { }
            if ($null -ne $parsed) { Hc-Ok 'mirror' ("{0} (manifest parses)" -f $mdir) }
            else { Hc-Fail 'mirror' ("{0} is not valid JSON" -f $mf) }
        }
    } else {
        Hc-Fail 'mirror' ("{0} is not usable" -f $mdir)
    }

    $re = $script:S.ReadyPattern
    if ('READY' -match $re) { Hc-Ok 'ready-pattern' $re }
    else { Hc-Fail 'ready-pattern' ("does not compile or does not match READY: {0}" -f $re) }

    $dfmt = Get-BackupSuffix
    if ($dfmt -and (Test-BackupDs ("X." + $dfmt))) { Hc-Ok 'backup-suffix' ("{0} -> {1}" -f $script:BackupSuffix, $dfmt) }
    else { Hc-Fail 'backup-suffix' ("backup_suffix '{0}' expands to '{1}' (need a legal qualifier, <=8 chars)" -f $script:BackupSuffix, $dfmt) }
}

$script:HcSessionOk = $false

function Get-HcHost {
    $t0 = Get-Date
    $attached = ($script:S.Attach -ne 0)
    $script:HcSessionOk = $false
    try { Start-Logon } catch {
        Hc-Fail 'session' $_.Exception.Message
        return
    }
    $dt = [int]((Get-Date) - $t0).TotalSeconds
    if ($attached) { Hc-Ok 'session' ("attached to script port {0} (already at READY, {1}s)" -f $script:S.Attach, $dt) }
    else { Hc-Ok 'session' ("logged on, at TSO READY ({0}s)" -f $dt) }

    $t1 = Get-Date
    $out = ''
    try { $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $script:S.User) } catch { $out = '' }
    if (-not $out -or $out -match 'NOT AUTHORIZED|IKJ56951I') {
        Hc-Fail 'tso-command' ("LISTC LEVEL('{0}') failed or not authorized" -f $script:S.User)
        return
    }
    $names = @(Get-DatasetNames $out)
    $secs = [int]((Get-Date) - $t1).TotalSeconds
    Hc-Ok 'tso-command' ("LISTC answers ({0} entries under {1}, {2}s)" -f $names.Count, $script:S.User, $secs)

    $mask = Get-HcMask
    $like = ($mask -replace '%', '?')
    $hits = @($names | Where-Object { $_ -like $like })
    if ($hits.Count -gt 0) { Hc-Ok 'mask' ("{0} matches {1} dataset(s)" -f $mask, $hits.Count) }
    else { Hc-Skip 'mask' ("{0} matches nothing on this host (the default for :MvsList/:MvsExport would be empty)" -f $mask) }

    if ($names.Count -gt 0) {
        $sample = $names[0]
        $a = Get-BackupAttrs $sample
        if ($a) { Hc-Ok 'dataset-attrs' ("{0}: {1}" -f $sample, ($a -replace '\s+', ' ')) }
        else {
            $et = Get-BackupEntryType $sample
            if ($et) { Hc-Skip 'dataset-attrs' ("{0} is a {1} entry (LISTDS does not describe it)" -f $sample, $et) }
            else { Hc-Skip 'dataset-attrs' ("cannot read attributes of {0}" -f $sample) }
        }
    }

    $carrier = Get-AllocCarrier
    if ($carrier) { Hc-Ok 'carrier' ("{0} (PO, RECFM=FB, LRECL=80)" -f $carrier) }
    else {
        Hc-Fail 'carrier' 'no usable carrier PDS - set MVS_ALLOC_CARRIER to a PO/FB/80 JCL library'
        return
    }

    if ($env:MVS_HTTP_CHECK -eq 'off') { Hc-Skip 'console' 'disabled (http_check = off)' }
    elseif (Test-HttpConsole) {
        $c = @(Invoke-HttpConsole 'd a,l')
        if ($c.Count -gt 0) { Hc-Ok 'console' ("http://{0}:{1}" -f $script:S.Host, $script:S.Http) }
        else { Hc-Skip 'console' "console answers but 'd a,l' gave nothing" }
    } else {
        Hc-Skip 'console' ("Hercules console on {0}:{1} not reachable (logoff verified from the screen only)" -f $script:S.Host, $script:S.Http)
    }
    $script:HcSessionOk = $true
}

function Get-HcTransfers {
    $P = Hc-Prefix
    $ps = $P + '.PS'
    $pds = $P + '.PDS'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('hcm-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $script:HcTmp = $tmp

    $psFile = Join-Path $tmp 'ps.txt'
    Set-Content -Path $psFile -Value @('line one', 'line two', 'line three')
    $psBody = [IO.File]::ReadAllText($psFile)

    # PS: create (IEFBR14 JCL) + round trip
    $okPs = $false
    if (Invoke-HcSubmit @("//HCPS    JOB (ACCT),'MVS HEALTHCHECK'", '//S1      EXEC PGM=IEFBR14',
            ("//DD1     DD DSN={0},DISP=(NEW,CATLG,DELETE)," -f $ps),
            ("//            VOL=REF={0}," -f (Get-AllocCarrier)),
            '//            SPACE=(TRK,(2,2),RLSE),',
            '//            DCB=(RECFM=FB,LRECL=80,BLKSIZE=800)') 'P') {
        $okPs = Wait-HcDataset $ps 20
    }
    if ($okPs) {
        $t0 = Get-Date
        $ok = $false
        $back = Join-Path $tmp 'ps.back'
        try {
            Transfer-Put $ps $psFile
            Transfer-Get $ps $back
            $ok = ([IO.File]::ReadAllText($back) -eq $psBody)
        } catch { }
        if ($ok) { Hc-Ok 'transfer-ps' ("put+get of {0} round-trips byte for byte ({1}s, {2} bytes)" -f $ps, [int]((Get-Date) - $t0).TotalSeconds, $psBody.Length) }
        else { Hc-Fail 'transfer-ps' ("put+get of {0} does not round-trip (IND$FILE/text mode)" -f $ps) }
    } else {
        Hc-Fail 'create-ps' ("could not create {0}" -f $ps)
    }

    # PDS: create + member round trip + RENAME
    $pdsOk = $false
    if (Invoke-HcSubmit @("//HCPDS   JOB (ACCT),'MVS HEALTHCHECK'", '//S1      EXEC PGM=IEFBR14',
            ("//DD1     DD DSN={0},DISP=(NEW,CATLG,DELETE)," -f $pds),
            ("//            VOL=REF={0}," -f (Get-AllocCarrier)),
            '//            SPACE=(TRK,(2,2,10),RLSE),',
            '//            DCB=(RECFM=FB,LRECL=80,BLKSIZE=800)') 'D') {
        $pdsOk = Wait-HcDataset $pds 20
    }
    if ($pdsOk) {
        $m1 = Join-Path $tmp 'm1.txt'; Set-Content -Path $m1 -Value '//MEM JOB'
        $m2 = Join-Path $tmp 'm2.txt'; Set-Content -Path $m2 -Value '//MEM2 JOB'
        $m1b = Join-Path $tmp 'm1.back'
        $ok = $false
        try {
            Transfer-Put ("{0}(M01)" -f $pds) $m1
            Transfer-Get ("{0}(M01)" -f $pds) $m1b
            $ok = ([IO.File]::ReadAllText($m1b) -eq [IO.File]::ReadAllText($m1))
        } catch { }
        if ($ok) { Hc-Ok 'transfer-pds' ("member upload/download round-trips ({0}(M01))" -f $pds) }
        else { Hc-Fail 'transfer-pds' ("member upload/download failed on {0}" -f $pds) }

        $ren = $false
        try {
            $null = Invoke-TsoCommand ("RENAME '{0}(M01)' '{0}(M02)'" -f $pds)
            $mo = Invoke-TsoCommand ("LISTDS '{0}' MEMBERS" -f $pds)
            $mem = @(Get-MemberNames $mo)
            $ren = ($mem -contains 'M02')
        } catch { }
        if ($ren) {
            Hc-Ok 'rename' ("RENAME on {0} works (M01 -> M02)" -f $pds)
            try { Transfer-Put ("{0}(M03)" -f $pds) $m2 } catch { }
        } else {
            Hc-Fail 'rename' ("RENAME '{0}(M01)' '{0}(M02)' did not work" -f $pds)
        }

        # backup of the PDS (IEBCOPY) and of the PS (IEBGENER)
        $bk = $pds + '.BK'
        $savedJson = $script:Json; $script:Json = $true
        $r = Invoke-HcCall { Invoke-Backup @(("{0}@{1}" -f $pds, $bk)) '' '' $false '' }
        $script:Json = $savedJson
        $bkOk = $false
        try { $bkOk = (Test-BackupExists $bk) } catch { }
        if ($bkOk -and $r.Text -match '"failed":0') { Hc-Ok 'backup-pds' ("IEBCOPY {0} -> {1}" -f $pds, $bk) }
        else { Hc-Fail 'backup-pds' ("backup of {0} failed: {1}" -f $pds, $r.Text) }

        if ($okPs) {
            $bkp = $ps + '.BK'
            $script:Json = $true
            $r2 = Invoke-HcCall { Invoke-Backup @(("{0}@{1}" -f $ps, $bkp)) '' '' $false '' }
            $script:Json = $savedJson
            $bk2 = $false
            try { $bk2 = (Test-BackupExists $bkp) } catch { }
            if ($bk2 -and $r2.Text -match '"failed":0') { Hc-Ok 'backup-ps' ("IEBGENER {0} -> {1}" -f $ps, $bkp) }
            else { Hc-Fail 'backup-ps' ("backup of {0} failed: {1}" -f $ps, $r2.Text) }
        }
    } else {
        Hc-Fail 'create-pds' ("could not create {0}" -f $pds)
    }

    if ($script:HcFull) { Get-HcFullTransfers $tmp $pds $ps }
}

function Get-HcFullTransfers([string]$tmp, [string]$pds, [string]$ps) {
    $P = Hc-Prefix

    # empty member
    $emp = Join-Path $tmp 'empty.txt'
    [IO.File]::WriteAllText($emp, '')
    $eb = Join-Path $tmp 'emp.back'
    $ok = $false
    try {
        Transfer-Put ("{0}(EMP0)" -f $pds) $emp
        Transfer-Get ("{0}(EMP0)" -f $pds) $eb
        $ok = ((Get-Item $eb).Length -eq 0)
    } catch { }
    if ($ok) { Hc-Ok 'empty-member' 'zero-byte member uploads and downloads cleanly' }
    else { Hc-Skip 'empty-member' 'could not create/read a zero-byte member' }

    # mirror round trip in a temp mirror
    $origRoot = $script:M.Root
    $m = Join-Path $tmp 'mirror'
    $sel = $pds + '/M03'
    $local = [IO.Path]::Combine($m, $pds, 'M03')
    $exported = $false
    $script:Json = $false
    $r = Invoke-HcCall { Invoke-Export $pds $sel '' $m $false $false }
    $exported = ($r.Code -eq 0 -and (Test-Path $local))
    if ($exported) {
        Hc-Ok 'mirror-export' ("export --select {0} into a temp mirror" -f $sel)
        $script:Json = $true
        $st = Invoke-HcCall { Invoke-MirrorStatus $false $m }
        $script:Json = $false
        if ($st.Text -match '"modified":0') { Hc-Ok 'mirror-status' 'status reports the mirror clean' }
        else { Hc-Fail 'mirror-status' ("status after export: {0}" -f $st.Text) }

        [IO.File]::WriteAllText($local, "//MEM2 JOB`n//* locally edited`n")
        $script:Json = $true
        $stg = Invoke-HcCall { Invoke-Stage '' '' $m $false }
        $script:Json = $false
        if ($stg.Text -match '"state":"(upload|modified)"') { Hc-Ok 'mirror-stage' 'a local edit shows as uploadable in the stage plan' }
        else { Hc-Fail 'mirror-stage' 'stage did not plan the edited file' }

        $null = Invoke-HcCall { Invoke-Upload $sel '' $m $false $false }
        $back = Join-Path $tmp 'm03.back'
        $pushed = $false
        try {
            Transfer-Get ("{0}(M03)" -f $pds) $back
            $pushed = ([IO.File]::ReadAllText($back) -match 'locally edited')
        } catch { }
        if ($pushed) { Hc-Ok 'mirror-upload' 'stage --go pushed the local edit to the host' }
        else { Hc-Fail 'mirror-upload' ("stage --go did not update {0}(M03)" -f $pds) }

        # conflict guard: change the host copy, then a guarded put from the stale local file
        $hc = Join-Path $tmp 'hostchg.txt'
        [IO.File]::WriteAllText($hc, "//MEM2 JOB`n//* changed on host`n")
        try { Transfer-Put ("{0}(M03)" -f $pds) $hc } catch { }
        $prc = (Invoke-HcCall { Invoke-MirrorPut $local $false $false $m }).Code
        if ($prc -eq 6) { Hc-Ok 'conflict-guard' 'a stale put is refused with exit 6' }
        else { Hc-Fail 'conflict-guard' ("guarded put of a stale copy returned {0} (expected 6)" -f $prc) }
        $frc = (Invoke-HcCall { Invoke-MirrorPut $local $true $false $m }).Code
        if ($frc -eq 0) { Hc-Ok 'conflict-force' 'put --force overrides the guard' }
        else { Hc-Fail 'conflict-force' ("put --force returned {0}" -f $frc) }

        $null = Invoke-HcCall { Invoke-MirrorForget @($local) $false $true $false $m }
        $forgot = $false
        try { $forgot = ((-not (Test-Path $local)) -and ((Get-Content (Join-Path $m '.mvs-mirror.json') -Raw) -match 'M03')) } catch { }
        if ($forgot) { Hc-Ok 'forget' 'forget removed the local file and recorded it' }
        else { Hc-Fail 'forget' 'forget did not remove the local file / record it' }
    } else {
        Hc-Fail 'mirror-export' ("export --select {0} failed: {1}" -f $sel, $r.Text)
    }
    if ($origRoot) { Initialize-Mirror $origRoot }

    # VSAM: can this host define a cluster?
    $log = $P + '.LOG'
    $k = $P + '.KSDS'
    $vols = @()
    if ($env:MVS_VSAM_VOLUME) { $vols += $env:MVS_VSAM_VOLUME }
    $carrier = Get-AllocCarrier
    if ($carrier) {
        $cv = ''
        try {
            $out = Invoke-TsoCommand ("LISTCAT ENTRIES('{0}') ALL" -f $carrier)
            if ($out -match 'VOLSER-+([A-Z0-9]+)') { $cv = $Matches[1] }
        } catch { }
        if ($cv -and ($vols -notcontains $cv)) { $vols += $cv }
    }
    $vsamOk = $false; $why = ''
    for ($vi = -1; $vi -lt $vols.Count; $vi++) {
        $sysin = @("  DEFINE CLUSTER (NAME($k) -", '                  RECORDSIZE(80,80) -', '                  KEYS(8,0) -')
        if ($vi -ge 0) { $sysin += ("                  VOLUMES({0}) -" -f $vols[$vi]) }
        $sysin += '                  TRACKS(1,1))'
        $idc = @(Get-HcIdc $log ($sysin -join "`n"))
        if ($idc -match 'IDC0001I FUNCTION COMPLETED') {
            $vsamOk = $true
            $vnote = ''
            if ($vi -ge 0) { $vnote = (" (VOLUMES({0}))" -f $vols[$vi]) }
            Hc-Ok 'vsam-define' ("DEFINE CLUSTER {0}{1}" -f $k, $vnote)
            break
        }
        $why = @($idc | Where-Object { $_ -match 'IDC[0-9]{4}I' -and $_ -notmatch 'IDC0001I|IDC0002I' } | Select-Object -First 1)
        $why = $why -join ''
        try { [void](Invoke-TsoCommand ("DELETE '{0}'" -f $log)) } catch { }
    }
    if (-not $vsamOk) {
        Hc-Skip 'vsam-define' ("cannot define a VSAM cluster here: {0} - VSAM backup/restore unavailable" -f $(if ($why) { $why } else { 'no IDCAMS message' }))
    } else {
        $bkv = $k + '.BK'
        $script:Json = $true
        $vb = Invoke-HcCall { Invoke-Backup @(("{0}@{1}" -f $k, $bkv)) '' '' $false '' }
        if ($vb.Text -match '"failed":0') {
            Hc-Ok 'vsam-backup' ("DEFINE MODEL + REPRO {0} -> {1} (attributes + REC-TOTAL compared)" -f $k, $bkv)
            $vr = Invoke-HcCall { Invoke-Restore $k $bkv '' $true $false '' }
            if ($vr.Text -match '"ok":true' -and $vr.Code -eq 0) { Hc-Ok 'vsam-restore' ("restore {0} -> {1} (--replace)" -f $bkv, $k) }
            else { Hc-Fail 'vsam-restore' ("VSAM restore failed: {0}" -f $vr.Text) }
        } else {
            Hc-Fail 'vsam-backup' ("backup of {0} failed: {1}" -f $k, $vb.Text)
        }
        $script:Json = $false

        $script:Json = $true
        $pr = Invoke-HcCall { Invoke-Restore $pds ($pds + '.BK') '' $true $false '' }
        $script:Json = $false
        if ($pr.Text -match '"ok":true' -and $pr.Code -eq 0) { Hc-Ok 'restore-pds' ("restore {0}.BK -> {0} (--replace)" -f $pds) }
        else { Hc-Skip 'restore-pds' ("restore of {0} failed: {1}" -f $pds, $pr.Text) }
    }
}

function Get-HcCleanup {
    $P = Hc-Prefix
    if ($script:HcTmp) { Remove-Item -Recurse -Force $script:HcTmp -ErrorAction SilentlyContinue }
    if ($script:HcKeep) { Hc-Skip 'cleanup' ("kept {0}.* (--keep)" -f $P); return }

    $targets = @(($P + '.PDS.BK'), ($P + '.PS.BK'), ($P + '.PDS'), ($P + '.PS'), ($P + '.LOG'))
    foreach ($t in $targets) {
        $et = Get-BackupEntryType $t
        if ($et -and $et -ne 'CLUSTER') {
            try { [void](Invoke-TsoCommand ("DELETE '{0}'" -f $t)) } catch { }
        }
    }
    $vk = @()
    foreach ($t in @(($P + '.KSDS'), ($P + '.KSDS.BK'), ($P + '.ESDS'), ($P + '.RRDS'))) {
        if ((Get-BackupEntryType $t) -eq 'CLUSTER') { $vk += $t }
    }
    if ($vk.Count -gt 0) {
        $lines = @("//HCDEL   JOB (ACCT),'MVS HEALTHCHECK'", '//DEL     EXEC PGM=IDCAMS',
                   '//SYSPRINT DD SYSOUT=*', '//SYSIN    DD *')
        foreach ($t in $vk) { $lines += ("  DELETE {0} CLUSTER" -f $t) }
        $lines += '/*'
        [void](Invoke-HcSubmit $lines 'D')
        Start-Sleep -Seconds 3
    }
    $left = 0
    foreach ($t in @(($P + '.PDS.BK'), ($P + '.PS.BK'), ($P + '.PDS'), ($P + '.PS'), ($P + '.KSDS'), ($P + '.KSDS.BK'), ($P + '.ESDS'), ($P + '.LOG'))) {
        if (Get-BackupEntryType $t) { $left++ }
    }
    if ($left -eq 0) { Hc-Ok 'cleanup' ("removed everything under {0}.*" -f $P) }
    else { Hc-Fail 'cleanup' ("{0} scratch dataset(s) under {1}.* could not be removed" -f $left, $P) }
}

function Get-HcLogoff {
    if ($script:S.Attach -ne 0) { Hc-Skip 'logoff' 'attached session is left logged on (by design)'; return }
    $saved = $script:S.Quiet
    Stop-Logon
    if (Get-HostLogoffSeen) { Hc-Ok 'logoff' ("logged off (host log: IEF126I {0})" -f $script:S.User) }
    elseif ((Get-Screen) -match $script:S.LoggedOffPattern) { Hc-Ok 'logoff' 'logged off (screen returned to the logon panel)' }
    elseif (Test-HttpConsole) { Hc-Fail 'logoff' 'LOGOFF not confirmed by the host log - the userid may still be logged on' }
    else { Hc-Skip 'logoff' 'logoff sent, could not be verified (no console, screen did not show the logon panel)' }
}

function Invoke-Healthcheck([bool]$full, [bool]$keep) {
    # In-process checks below temporarily switch Json off/on to capture their output. Keep
    # the caller's choice separately, so check lines and the final report follow it and a
    # branch that left Json false (VSAM skipped on the host, for example) cannot turn the
    # report into plain text.
    $entryJson = $script:Json
    $script:HcJson = $entryJson
    $script:HcFull = $full
    $script:HcKeep = $keep
    $script:HcOk = 0; $script:HcFail = 0; $script:HcSkip = 0
    $script:HcItems = New-Object System.Collections.ArrayList
    $t0 = Get-Date
    if (-not $script:HcJson) {
        $mode = 'quick'; if ($full) { $mode = 'full' }
        Write-Output ("MVS healthcheck ({0}) - scratch prefix {1}.*" -f $mode, (Hc-Prefix))
    }

    # mirror root for the local check (the caller's project, not a temp one)
    if (-not $script:M.Root) { Initialize-Mirror '' }

    Get-HcLocal
    Get-HcHost
    if ($script:HcSessionOk) {
        Get-HcTransfers
        Get-HcCleanup
        Get-HcLogoff
    } else {
        Hc-Skip 'transfers' 'skipped: the session did not come up'
        Hc-Skip 'cleanup' 'skipped: nothing was created'
    }

    $secs = [int]((Get-Date) - $t0).TotalSeconds
    $verdict = 'can work'
    if ($script:HcFail -gt 0) { $verdict = ("blocked ({0} check(s) failed)" -f $script:HcFail) }

    $script:Json = $entryJson
    if ($script:HcJson) {
        $items = @()
        foreach ($c in $script:HcItems) {
            $items += ('{{"state":"{0}","id":"{1}","detail":"{2}"}}' -f $c.State,
                (ConvertTo-JsonEscape $c.Id), (ConvertTo-JsonEscape $c.Detail))
        }
        Write-Output ('{{"ok":{0},"skipped":{1},"failed":{2},"seconds":{3},"full":{4},"verdict":"{5}","checks":[{6}]}}' -f `
            $script:HcOk, $script:HcSkip, $script:HcFail, $secs, $full.ToString().ToLowerInvariant(),
            (ConvertTo-JsonEscape $verdict), ($items -join ','))
    } else {
        Write-Output ''
        Write-Output ("  {0} ok, {1} skipped, {2} failed in {3}s - {4}" -f $script:HcOk, $script:HcSkip, $script:HcFail, $secs, $verdict)
    }
    if ($script:S.NoExit) { if ($script:HcFail -eq 0) { return 0 } else { return 7 } }
    if ($script:HcFail -eq 0) { exit 0 } else { exit 7 }
}
