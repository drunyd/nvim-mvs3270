# Host-side dataset backups (PowerShell): the data never leaves MVS.
#
#   PO (PDS/PDSE, load libraries, program objects) -> IEBCOPY  COPY INDD=... OUTDD=...
#   PS (sequential)                                -> IEBGENER
# Target defaults to <DS>.<suffix> (backup_suffix, default D%y%m%d). Nothing is deleted or
# overwritten: an existing target is reported and skipped. Sourced by bin/mvs.ps1.

$script:BackupSuffix = 'D%y%m%d'
if ($env:MVS_BACKUP_SUFFIX) { $script:BackupSuffix = $env:MVS_BACKUP_SUFFIX }
$script:BackupJobCard = $env:MVS_BACKUP_JOB_CARD

function Test-BackupDs([string]$ds) {
    if (-not $ds -or $ds.Length -gt 44) { return $false }
    return ($ds -match '^[A-Z@#$][A-Z0-9@#$]{0,7}(\.[A-Z@#$][A-Z0-9@#$]{0,7})*$')
}

function Get-BackupSuffix {
    # strftime through .NET: %y %m %d %H %M are the ones anyone needs
    $now = Get-Date
    $s = $script:BackupSuffix
    if (-not $s) { $s = 'D%y%m%d' }
    $s = $s -replace '%y', $now.ToString('yy')
    $s = $s -replace '%Y', $now.ToString('yyyy')
    $s = $s -replace '%m', $now.ToString('MM')
    $s = $s -replace '%d', $now.ToString('dd')
    $s = $s -replace '%H', $now.ToString('HH')
    $s = $s -replace '%M', $now.ToString('mm')
    return $s
}

function Get-BackupSuffixRegex {
    $s = $script:BackupSuffix
    $out = ''
    for ($i = 0; $i -lt $s.Length; $i++) {
        if ($i + 1 -lt $s.Length) {
            $two = $s.Substring($i, 2)
            if ($two -in @('%y','%Y','%m','%d','%H','%M')) { $out += '[0-9][0-9]'; $i++; continue }
        }
        $c = [string]$s[$i]
        if ('\.*+?()[]{}|^$' -contains $c) { $out += '\' + $c } else { $out += $c }
    }
    return ($out + '$')
}

function Get-BackupAttrs([string]$ds) {
    # "recfm lrecl blksize dsorg" or $null when the dataset is not catalogued
    $out = ''
    try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds) } catch { return $null }
    if (-not $out -or $out -notmatch '--RECFM') { return $null }
    if ($out -match 'NOT FOUND|NOT CATALOGED|IKJ56') { return $null }
    $lines = $out -split "`r?`n"
    for ($i = 0; $i -lt $lines.Count - 1; $i++) {
        if ($lines[$i] -match '--RECFM-LRECL-BLKSIZE-DSORG') { return $lines[$i + 1].Trim() }
    }
    return $null
}

function Test-BackupExists([string]$ds) {
    $a = Get-BackupAttrs $ds
    if (-not $a) { return $false }
    if ($a -match '^\*\*') { return $false }
    return ($a -match '^[A-Z]')
}

function Get-BackupMemberCount([string]$ds) {
    $out = ''
    try { $out = Invoke-TsoCommand ("LISTDS '{0}' MEMBERS" -f $ds) } catch { return 0 }
    if (-not $out) { return 0 }
    return @($out -split "`r?`n" | Where-Object { $_ -match '^[A-Z0-9@#$]{1,8}$' }).Count
}

function Get-BackupHostList([string]$ds) {
    $out = ''
    try { $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $ds) } catch { return @() }
    if (-not $out) { return @() }
    $re = '(?:ENTRY|NONVSAM)\s+-*\s*(' + [regex]::Escape($ds) + '\.[A-Z0-9@#$.]+)'
    $names = @()
    foreach ($line in ($out -split "`r?`n")) {
        $m = [regex]::Match($line, $re)
        if ($m.Success) { $names += $m.Groups[1].Value }
    }
    $suffixRe = Get-BackupSuffixRegex
    return @($names | Sort-Object -Unique | Where-Object { $_ -match $suffixRe })
}

function Get-BackupJobCard([string]$job) {
    if ($script:BackupJobCard) { return ($script:BackupJobCard -replace '@JOB@', $job) }
    return ("//{0} JOB (ACCT),'MVS3270 BACKUP'" -f $job)
}

function New-BackupJcl([string]$job, $steps) {
    $lines = @(Get-BackupJobCard $job)
    $n = 0
    foreach ($s in $steps) {
        $n++
        $step = 'BK{0:D4}' -f $n
        if ($s.Dsorg -eq 'PO') {
            $lines += ("//{0} EXEC PGM=IEBCOPY" -f $step)
            $lines += '//SYSPRINT DD SYSOUT=*'
            $lines += '//SYSUT3   DD UNIT=SYSDA,SPACE=(CYL,(1,1))'
            $lines += '//SYSUT4   DD UNIT=SYSDA,SPACE=(CYL,(1,1))'
            $lines += ("//IN       DD DSN={0},DISP=SHR" -f $s.Ds)
            $lines += ("//OUT      DD DSN={0},DISP=(NEW,CATLG,DELETE)," -f $s.Target)
            $lines += ("//            VOL=REF={0}," -f $s.Ds)
            $lines += ("//            DCB={0}," -f $s.Ds)
            $lines += '//            SPACE=(CYL,(5,10,50),RLSE)'
            $lines += '//SYSIN    DD *'
            $lines += '  COPY INDD=IN,OUTDD=OUT'
            $lines += '/*'
        } else {
            $lines += ("//{0} EXEC PGM=IEBGENER" -f $step)
            $lines += '//SYSPRINT DD SYSOUT=*'
            $lines += ("//SYSUT1   DD DSN={0},DISP=SHR" -f $s.Ds)
            $lines += ("//SYSUT2   DD DSN={0},DISP=(NEW,CATLG,DELETE)," -f $s.Target)
            $lines += ("//            VOL=REF={0}," -f $s.Ds)
            $lines += ("//            DCB={0}," -f $s.Ds)
            $lines += '//            SPACE=(CYL,(5,10),RLSE)'
            $lines += '//SYSIN    DD DUMMY'
        }
    }
    return $lines
}

# mvs backup DS[@TARGET]... [--suffix S] [--dry-run] [--to DIR] [--json]
# mvs backup --list DS
function Invoke-Backup([string[]]$items, [string]$suffix, [string]$to, [bool]$dryRun, [string]$listDs,
                       [bool]$plan = $false, [bool]$check = $false, [bool]$save = $false) {
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }
    if ($suffix) { $script:BackupSuffix = $suffix }

    if ($listDs) {
        Require-Password
        Start-Logon
        $names = @(Get-BackupHostList $listDs)
        if ($script:Json) {
            $q = ($names | ForEach-Object { '"' + (ConvertTo-JsonEscape $_) + '"' }) -join ','
            Write-Output ('{{"ds":"{0}","host":[{1}]}}' -f (ConvertTo-JsonEscape $listDs), $q)
        } else {
            if ($names.Count -eq 0) { Write-Info ("no backups of {0} on the host" -f $listDs) }
            foreach ($n in $names) { Write-Output $n }
        }
        return
    }

    if ($plan) {
        # The panel's data: local by default (the manifest's backups and the saved plan);
        # --check adds the host's answer, --save writes the list back.
        $dfmt = Get-BackupSuffix
        $include = @()
        if ($env:MVS_BACKUP_INCLUDE) {
            foreach ($part in ($env:MVS_BACKUP_INCLUDE -split ',')) {
                if (-not $part) { continue }
                $want = $true; $target = ''; $id = $part
                if ($id -match '=n$') { $want = $false; $id = $id.Substring(0, $id.Length - 2) }
                elseif ($id -match '=w$') { $id = $id.Substring(0, $id.Length - 2) }
                if ($id.Contains('@')) { $target = $id.Substring($id.IndexOf('@') + 1); $id = $id.Substring(0, $id.IndexOf('@')) }
                $include += @{ Id = $id.ToUpperInvariant(); Target = $target; Want = $want }
            }
        }

        $state = Read-MirrorManifest
        $ids = New-Object System.Collections.ArrayList
        $addId = {
            param($n)
            $n = [string]$n
            if (-not $n) { return }
            if (-not $ids.Contains($n)) { [void]$ids.Add($n) }
        }
        foreach ($p in $state.Plan) { & $addId $p.Id }
        foreach ($b in $state.Backups) { & $addId $b.Id }
        foreach ($i in $include) { & $addId $i.Id }

        $catalog = @{}
        if ($check) {
            Require-Password
            Start-Logon
            $out = ''
            try { $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $script:S.User) } catch { $out = '' }
            if ($out) {
                foreach ($line in ($out -split "`r?`n")) {
                    $m = [regex]::Match($line, '(?:ENTRY|NONVSAM)\s+-*\s*([A-Z0-9@#$]+\.[A-Z0-9@#$.]+)')
                    if ($m.Success) { $catalog[$m.Groups[1].Value] = $true }
                }
            }
        }

        $rows = @()
        foreach ($id in $ids) {
            $target = ''; $want = $true; $at = ''; $exists = $false
            $p = $state.Plan | Where-Object { $_.Id -eq $id } | Select-Object -First 1
            if ($p) { $target = $p.Target; $want = $p.Want; $at = $p.At; $exists = $p.Exists }
            $i = $include | Where-Object { $_.Id -eq $id } | Select-Object -First 1
            if ($i) { if ($i.Target) { $target = $i.Target }; $want = $i.Want }
            if (-not $target) { $target = $id + '.' + $dfmt }
            if ($check) {
                $exists = $catalog.ContainsKey($target)
                $at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                if ($exists) { Write-Progress2 'note' ("{0}: {1} already exists on the host" -f $id, $target) }
            }
            $rows += @{ Id = $id; Target = $target; Want = $want; At = $at; Exists = $exists }
        }
        # only what is picked is remembered: a row added by mask and left un-picked is not part
        # of the list, so the next :MvsBackup does not show it again
        if ($save) { Save-BackupPlan @($rows | Where-Object { $_.Want }) }

        if ($script:Json) {
            $r = @()
            foreach ($row in $rows) {
                $wantText = 'true'; if (-not $row.Want) { $wantText = 'false' }
                $existText = 'false'; if ($row.Exists) { $existText = 'true' }
                $r += ('{{"id":"{0}","target":"{1}","want":{2},"exists":{3},"at":"{4}","found":[]}}' -f `
                    (ConvertTo-JsonEscape $row.Id), (ConvertTo-JsonEscape $row.Target), $wantText, $existText, $row.At)
            }
            $bk = @()
            foreach ($b in $state.Backups) {
                $okText = 'true'; if (-not $b.Ok) { $okText = 'false' }
                $bk += ('{{"id":"{0}","to":"{1}","at":"{2}","job":"{3}","ok":{4}}}' -f `
                    (ConvertTo-JsonEscape $b.Id), (ConvertTo-JsonEscape $b.To), $b.At,
                    (ConvertTo-JsonEscape $b.Job), $okText)
            }
            Write-Output ('{{"root":"{0}","suffix":"{1}","checked":{2},"rows":[{3}],"backups":[{4}]}}' -f `
                (ConvertTo-JsonEscape (Get-MirrorRelativeRoot)), (ConvertTo-JsonEscape $dfmt),
                $check.ToString().ToLowerInvariant(), ($r -join ','), ($bk -join ','))
        } else {
            foreach ($row in $rows) {
                $tag = ' '; if ($row.Want) { $tag = '*' }
                $note = ''; if ($row.Exists) { $note = 'exists on the host' }
                Write-Output ('{0} {1,-32} -> {2,-32} {3}' -f $tag, $row.Id, $row.Target, $note)
            }
        }
        return
    }

    if (-not $items -or $items.Count -eq 0) { Emit-Error 'backup: DS[@TARGET] expected' 2 }
    $dfmt = Get-BackupSuffix
    Require-Password
    Start-Logon

    $steps = @()
    $skipped = @()
    foreach ($item in $items) {
        $ds = $item
        $target = ''
        if ($item.Contains('@')) {
            $ds = $item.Substring(0, $item.IndexOf('@'))
            $target = $item.Substring($item.IndexOf('@') + 1)
        }
        $ds = $ds.ToUpperInvariant()
        if (-not $target) { $target = $ds + '.' + $dfmt }
        $target = $target.ToUpperInvariant()

        if (-not (Test-BackupDs $ds)) { $skipped += @{ Id = $ds; Reason = 'not a valid dataset name' }; continue }
        $attrs = Get-BackupAttrs $ds
        if (-not $attrs) { $skipped += @{ Id = $ds; Reason = 'not catalogued on the host' }; continue }
        $f = $attrs -split '\s+'
        $recfm = $f[0]; $lrecl = $f[1]; $blksize = $f[2]; $dsorg = $f[3]
        if ($dsorg -eq '**') { $dsorg = 'PS' }
        if ($dsorg -notin @('PO','PS')) {
            $skipped += @{ Id = $ds; Reason = ("DSORG={0} is not supported (PO or PS)" -f $dsorg) }; continue
        }
        if (-not (Test-BackupDs $target)) {
            $skipped += @{ Id = $ds; Reason = ("target '{0}' is not a valid dataset name" -f $target) }; continue
        }
        if ($target -eq $ds) { $skipped += @{ Id = $ds; Reason = 'the target is the dataset itself' }; continue }
        if (Test-BackupExists $target) { $skipped += @{ Id = $ds; Reason = ("{0} already exists" -f $target) }; continue }
        $steps += @{ Ds = $ds; Target = $target; Dsorg = $dsorg; Recfm = $recfm; Lrecl = $lrecl; Blksize = $blksize }
    }

    if ($steps.Count -eq 0) {
        if ($script:Json) {
            $q = ($skipped | ForEach-Object { '{{"id":"{0}","reason":"{1}"}}' -f (ConvertTo-JsonEscape $_.Id), (ConvertTo-JsonEscape $_.Reason) }) -join ','
            Write-Output ('{{"job":"","submitted":0,"ok":0,"failed":0,"skipped":[{0}]}}' -f $q)
        } else {
            Write-Info 'backup: nothing to do'
            foreach ($s in $skipped) { Write-Info ("  {0}: {1}" -f $s.Id, $s.Reason) }
        }
        if ($script:S.NoExit) { return 7 }
        exit 7
    }

    $jcl = @(New-BackupJcl 'MVSBKP' $steps)
    if ($dryRun) {
        foreach ($l in $jcl) { Write-Output $l }
        return
    }

    $carrier = Get-AllocCarrier
    if (-not $carrier) { Emit-Error 'backup: no carrier PDS to submit the JCL from (set MVS_ALLOC_CARRIER)' 3 }
    $member = 'B' + (Get-Random -Minimum 100000 -Maximum 999999)
    $path = [IO.Path]::Combine($script:S.CacheDir, 'backup.jcl')
    [IO.File]::WriteAllText($path, (($jcl -join "`n") + "`n"))
    Write-Progress2 'note' ('submitting {0} backup step(s) via {1}({2})' -f $steps.Count, $carrier, $member)
    Transfer-Put ("{0}({1})" -f $carrier, $member) $path
    Remove-Item -Force $path -ErrorAction SilentlyContinue
    $out = ''
    try { $out = Invoke-TsoCommand ("SUBMIT '{0}({1})'" -f $carrier, $member) } catch { $out = '' }
    try { [void](Invoke-TsoCommand ("DELETE '{0}({1})'" -f $carrier, $member)) } catch { }
    $jobid = ''
    if ($out -match '\((JOB[0-9]+)\)') { $jobid = $Matches[1] }
    if ($out -notmatch 'SUBMITTED') {
        try { [void](Invoke-TsoCommand ("DELETE '{0}({1})'" -f $carrier, $member)) } catch { }
        Emit-Error 'backup: SUBMIT did not accept the job' 5
        return
    }
    Write-Progress2 'job' ('{0}({1}) -> {2}' -f $carrier, $member, $(if ($jobid) { $jobid } else { 'submitted' }))

    $nOk = 0; $nFail = 0
    foreach ($s in $steps) {
        $tries = 0
        while (-not (Test-BackupExists $s.Target) -and $tries -lt 30) { Start-Sleep -Seconds 2; $tries++ }
        if (-not (Test-BackupExists $s.Target)) {
            Write-Progress2 'fail' ('{0}: did not appear within 60s' -f $s.Target)
            $nFail++
            Record-Backup $s.Ds $s.Target $jobid $false
            continue
        }
        $ok = $true
        $srcAttrs = Get-BackupAttrs $s.Ds
        $tgtAttrs = Get-BackupAttrs $s.Target
        if (-not $srcAttrs -or -not $tgtAttrs) { $ok = $false }
        else {
            $sf = ($srcAttrs -split '\s+')
            $tf = ($tgtAttrs -split '\s+')
            if ($sf[0] -ne $tf[0] -or $sf[2] -ne $tf[2]) { $ok = $false }
            if ($ok -and $sf[3] -eq 'PO') {
                if ((Get-BackupMemberCount $s.Ds) -ne (Get-BackupMemberCount $s.Target)) { $ok = $false }
            }
        }
        if ($ok) {
            Write-Progress2 'ok' ('{0} -> {1}' -f $s.Ds, $s.Target)
            $nOk++
            Record-Backup $s.Ds $s.Target $jobid $true
        } else {
            Write-Progress2 'fail' ('{0} -> {1}: the copy does not match (job {2})' -f $s.Ds, $s.Target, $jobid)
            $nFail++
            Record-Backup $s.Ds $s.Target $jobid $false
        }
    }

    $rc = 0
    if ($skipped.Count -gt 0 -or $nFail -gt 0) { $rc = 7 }
    if ($script:Json) {
        $q = ($skipped | ForEach-Object { '{{"id":"{0}","reason":"{1}"}}' -f (ConvertTo-JsonEscape $_.Id), (ConvertTo-JsonEscape $_.Reason) }) -join ','
        Write-Output ('{{"job":"{0}","submitted":{1},"ok":{2},"failed":{3},"skipped":[{4}]}}' -f `
            (ConvertTo-JsonEscape $jobid), $steps.Count, $nOk, $nFail, $q)
    } else {
        Write-Output ('backup: {0} ok, {1} failed, {2} skipped{3}' -f $nOk, $nFail, $skipped.Count,
            $(if ($jobid) { ' (job ' + $jobid + ')' } else { '' }))
        foreach ($s in $skipped) { Write-Info ("  skipped {0}: {1}" -f $s.Id, $s.Reason) }
    }
    if ($script:S.NoExit) { return $rc }
    exit $rc
}
