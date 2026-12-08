# mvs3270 import - push the files of the project mirror that are not on MVS yet, creating the
# datasets they need. PowerShell counterpart of lib/import.sh; the behaviour is specified in
# docs/IMPORT.md and must stay identical to the bash one.
#
# Same rules: the folder is the plan (directory = dataset, file = member, root file =
# sequential dataset), strict naming (no folding, no truncation), .mvs-hold parks paths,
# .mvs-map carries explicit targets and DCB overrides.

# ------------------------------------------------------------------ names
function Test-ValidDsName([string]$name) {
    if (-not $name -or $name.Length -gt 44) { return $false }
    return [bool]($name -cmatch '^[A-Z@#$][A-Z0-9@#$]{0,7}(\.[A-Z@#$][A-Z0-9@#$]{0,7})*$')
}

function Test-ValidMemberName([string]$name) {
    return [bool]($name -cmatch '^[A-Z0-9@#$]{1,8}$')
}

# A file name becomes the member name: uppercased, and the extension dropped when that is
# what makes it legal (hello.jcl -> HELLO). Nothing else is invented.
function Get-MemberTarget([string]$name) {
    $n = $name.ToUpperInvariant()
    if (Test-ValidMemberName $n) { return $n }
    $dot = $n.IndexOf('.')
    if ($dot -gt 0) {
        $base = $n.Substring(0, $dot)
        if (Test-ValidMemberName $base) { return $base }
    }
    return ''
}

function Get-MemberSuggestion([string]$name) {
    $base = $name
    $dot = $base.IndexOf('.')
    if ($dot -gt 0) { $base = $base.Substring(0, $dot) }
    $base = ($base.ToUpperInvariant() -replace '[^A-Z0-9@#$]', '')
    if ($base.Length -gt 8) { $base = $base.Substring(0, 8) }
    return $base
}

# ------------------------------------------------------------------ control files
function Read-ImportHold([string]$root) {
    $set = @{}
    $path = Join-Path $root '.mvs-hold'
    if (Test-Path $path) {
        foreach ($line in (Get-Content $path -Encoding UTF8)) {
            $l = ($line -replace '#.*$', '').Trim()
            if ($l) { $set[$l] = $true }
        }
    }
    return $set
}

function Test-ImportHeld($hold, [string]$path) {
    $p = $path
    while ($p) {
        if ($hold.ContainsKey($p)) { return $true }
        $idx = $p.LastIndexOf('/')
        if ($idx -lt 0) { return $false }
        $p = $p.Substring(0, $idx)
    }
    return $false
}

function Read-ImportMap([string]$root) {
    $targets = @{}
    $dcbs = @{}
    $path = Join-Path $root '.mvs-map'
    if (Test-Path $path) {
        foreach ($line in (Get-Content $path -Encoding UTF8)) {
            $l = ($line -replace '#.*$', '').Trim()
            if (-not $l) { continue }
            $idx = $l.IndexOf('=')
            if ($idx -lt 0) { Write-Info ("map: ignoring line without '=': {0}" -f $l); continue }
            $key = $l.Substring(0, $idx).Trim()
            $val = $l.Substring($idx + 1).Trim()
            if ($key -match '^dcb\s+(.+)$') { $dcbs[$Matches[1].ToUpperInvariant()] = $val }
            else { $targets[$key] = $val }
        }
    }
    return @{ Targets = $targets; Dcbs = $dcbs }
}

function Get-DefaultDcb([string]$ds, [string]$kind) {
    $recfm = 'FB'; $lrecl = '80'; $blk = '8000'
    if ($kind -eq 'PO') {
        $q = $ds.Substring($ds.LastIndexOf('.') + 1)
        switch -Regex ($q) {
            '^(JCL|CNTL|CSD|JOB)$' { $blk = '3120' }
            '^(COBOL|CBL|ASM|PLI|PL1|REXX|REX|MACLIB)$' { $blk = '27920' }
        }
        return ('{0} {1} {2} DIR 10 TRACKS(5,5)' -f $recfm, $lrecl, $blk)
    }
    return ('{0} {1} {2} TRACKS(5,5)' -f $recfm, $lrecl, $blk)
}

# ------------------------------------------------------------------ scan
# Each row: @{ Local; Ds; Member; Kind; State; Note; Suggest }
function Get-ImportRows([string]$root) {
    $rows = New-Object System.Collections.ArrayList
    $map = Read-ImportMap $root
    $hold = Read-ImportHold $root

    foreach ($entry in (Get-ChildItem -Path $root -Force)) {
        $base = $entry.Name
        if ($base.StartsWith('.')) { continue }

        if ($entry.PSIsContainer) {
            $ds = $base
            if ($map.Targets.ContainsKey($base)) { $ds = ($map.Targets[$base] -split '\(')[0] }
            if (-not (Test-ValidDsName $ds)) {
                $files = @(Get-ChildItem -Path $entry.FullName -File -Force)
                foreach ($f in $files) {
                    [void]$rows.Add(@{ Local = ($base + '/' + $f.Name); Ds = ''; Member = ''; Kind = 'MEM'
                                       State = 'unmapped'; Note = ("parent directory '{0}' is not a dataset name" -f $base)
                                       Suggest = (Get-MemberSuggestion $f.Name) })
                }
                if ($files.Count -eq 0) {
                    [void]$rows.Add(@{ Local = $base; Ds = ''; Member = ''; Kind = 'PO'; State = 'unmapped'
                                       Note = 'directory name is not a valid dataset (and it is empty)'; Suggest = '' })
                }
                continue
            }
            foreach ($f in (Get-ChildItem -Path $entry.FullName -File -Force)) {
                $local = $base + '/' + $f.Name
                $target = Get-MemberTarget $f.Name
                if ($target) {
                    [void]$rows.Add(@{ Local = $local; Ds = $ds; Member = $target; Kind = 'MEM'
                                       State = 'candidate'; Note = ''; Suggest = '' })
                } else {
                    [void]$rows.Add(@{ Local = $local; Ds = $ds; Member = ''; Kind = 'MEM'; State = 'unmapped'
                                       Note = 'member name is not 1-8 chars of A-Z 0-9 @ # $'
                                       Suggest = (Get-MemberSuggestion $f.Name) })
                }
            }
        } else {
            $ds = $base
            if ($map.Targets.ContainsKey($base)) { $ds = ($map.Targets[$base] -split '\(')[0] }
            if (Test-ValidDsName $ds) {
                [void]$rows.Add(@{ Local = $base; Ds = $ds; Member = ''; Kind = 'PS'
                                   State = 'candidate'; Note = ''; Suggest = '' })
            } else {
                [void]$rows.Add(@{ Local = $base; Ds = ''; Member = ''; Kind = 'PS'; State = 'unmapped'
                                   Note = 'file name is not a valid dataset name'
                                   Suggest = (Get-MemberSuggestion $base) })
            }
        }
    }

    # explicit mappings (for paths the rules cannot name, e.g. a directory called 'install')
    foreach ($key in $map.Targets.Keys) {
        $full = Join-Path $root $key
        if (-not (Test-Path $full)) { continue }
        $target = $map.Targets[$key]
        $tds = $target; $tmem = ''
        if ($target -match '^(.+)\((.+)\)$') { $tds = $Matches[1]; $tmem = $Matches[2] }
        for ($i = $rows.Count - 1; $i -ge 0; $i--) {
            if ($rows[$i].Local -eq $key) { $rows.RemoveAt($i) }
        }
        if ($tmem) {
            [void]$rows.Add(@{ Local = $key; Ds = $tds; Member = $tmem; Kind = 'MEM'; State = 'candidate'
                               Note = 'mapped'; Suggest = '' })
        } else {
            [void]$rows.Add(@{ Local = $key; Ds = $tds; Member = ''; Kind = 'PS'; State = 'candidate'
                               Note = 'mapped'; Suggest = '' })
        }
    }
    return $rows, $hold, $map
}

# Local state: held / binary / collision / synced / modified / upload.
function Complete-ImportRowsLocal($rows, $hold, [string]$root) {
    $state = Read-MirrorManifest
    $seen = @{}
    $ignoredIds = @{}
    $ignoredDs = @{}
    foreach ($i in $state.Ignored) { $ignoredIds[$i.Id] = $true; $ignoredDs[($i.Id -split '/')[0]] = $true }

    foreach ($r in $rows) {
        if ($r.State -eq 'candidate') {
            $id0 = $r.Ds; if ($r.Member) { $id0 = $r.Ds + '/' + $r.Member }
            if ($ignoredIds.ContainsKey($id0) -or $ignoredDs.ContainsKey($r.Ds)) {
                $r.State = 'ignored'; $r.Note = 'forgotten (:MvsForget) - still in .mvs-mirror.json'
            } elseif ((Test-ImportHeld $hold $r.Local) -or ($r.Ds -and (Test-ImportHeld $hold $r.Ds))) {
                $r.State = 'held'
            } elseif (Test-BinaryContent (Join-Path $root $r.Local)) {
                $r.State = 'binary'
            }
        }
        if ($r.State -eq 'candidate') {
            $id = $r.Ds
            if ($r.Member) { $id = $r.Ds + '/' + $r.Member }
            if ($seen.ContainsKey($id)) {
                $r.State = 'collision'; $r.Note = ('same target as ' + $seen[$id])
            } else {
                $seen[$id] = $r.Local
                $rec = Find-ManifestFile $id
                if ($rec -and $rec.Sha -and $rec.Sha -ne '-') {
                    $sha = Get-LocalHash (Join-Path $root $r.Local)
                    if ($sha -eq $rec.Sha) { $r.State = 'synced' } else { $r.State = 'modified' }
                } else {
                    $r.State = 'upload'
                }
            }
        }
    }
    # a collision is mutual
    $counts = @{}
    foreach ($r in $rows) {
        $id = $r.Ds; if ($r.Member) { $id = $r.Ds + '/' + $r.Member }
        if ($r.State -eq 'upload' -or $r.State -eq 'modified' -or $r.State -eq 'collision') {
            if ($counts.ContainsKey($id)) { $counts[$id]++ } else { $counts[$id] = 1 }
        }
    }
    foreach ($r in $rows) {
        $id = $r.Ds; if ($r.Member) { $id = $r.Ds + '/' + $r.Member }
        if (($r.State -eq 'upload' -or $r.State -eq 'modified' -or $r.State -eq 'collision') -and $counts[$id] -gt 1) {
            $r.State = 'collision'
            if (-not $r.Note) { $r.Note = 'another local file has the same target' }
        }
    }
    return $rows
}

# Host state: does the dataset exist, and with which DCB. A dataset the manifest calls
# "synced" but which is gone from the host goes back to "upload".
function Complete-ImportRowsHost($rows, $map) {
    $cache = @{}
    foreach ($r in $rows) {
        if (-not $r.Ds) { continue }
        if ($cache.ContainsKey($r.Ds)) { continue }
        $kind = 'PO'; if ($r.Kind -eq 'PS') { $kind = 'PS' }
        $existing = 'create'; $dcb = ''
        $out = ''
        try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $r.Ds) } catch { $out = '' }
        if ($out -match '--RECFM' -and $out -notmatch 'NOT FOUND|NOT CATALOGED') {
            $existing = 'exists'
            $attrs = Get-ListdsAttrs $out
            $dcb = ('{0} {1} {2}' -f $attrs.Recfm, $attrs.Lrecl, $attrs.Blksize)
            if ($kind -eq 'PO') { $dcb += ' DIR 10 TRACKS(5,5)' } else { $dcb += ' TRACKS(5,5)' }
        } else {
            # it has to be created: use the .mvs-map override, else the defaults per qualifier
            $dcb = $null
            if ($map -and $map.Dcbs.ContainsKey($r.Ds)) { $dcb = $map.Dcbs[$r.Ds] }
            if (-not $dcb) { $dcb = Get-DefaultDcb $r.Ds $kind }
        }
        $cache[$r.Ds] = @{ Kind = $kind; Existing = $existing; Dcb = $dcb }
    }
    foreach ($r in $rows) {
        if (-not $r.Ds) { $r.DatasetState = '-'; $r.Dcb = ''; continue }
        $info = $cache[$r.Ds]
        $r.DatasetState = $info.Existing
        if (-not $r.Dcb) { $r.Dcb = $info.Dcb }
        if ($r.State -eq 'synced' -and $info.Existing -eq 'create') {
            $r.State = 'upload'; $r.Note = 'dataset is gone from the host'
        }
    }
    return $rows
}

# The panel has to open instantly and without a session, so the plan can be built from the folder
# and the manifest alone; `stage --check` adds what only the host knows.
function Get-DatasetStateText([string]$state) {
    if (-not $state -or $state -eq '-') { return 'host?' }
    return $state
}

function Complete-ImportRowsLocalOnly($rows, $map) {
    foreach ($r in $rows) {
        if (-not $r.Ds) { $r.DatasetState = '-'; $r.Dcb = ''; continue }
        $kind = 'PO'; if ($r.Kind -eq 'PS') { $kind = 'PS' }
        $dcb = $null
        if ($map -and $map.Dcbs.ContainsKey($r.Ds)) { $dcb = $map.Dcbs[$r.Ds] }
        if (-not $dcb) { $dcb = Get-DefaultDcb $r.Ds $kind }
        $r.DatasetState = '-'
        if (-not $r.Dcb) { $r.Dcb = $dcb }
    }
    return $rows
}

function ConvertTo-ImportId([string]$value) {
    # DS(MEMBER) is what the plan displays; DS/MEMBER is what --select takes
    if ($value -match '^(.+)\((.+)\)$') { return ($Matches[1] + '/' + $Matches[2]) }
    return $value
}

function Test-ImportSelected($r, [string]$select, [string]$exclude) {
    $id = $r.Ds; if ($r.Member) { $id = $r.Ds + '/' + $r.Member }
    if ($exclude) {
        $ex = @($exclude -split ',' | ForEach-Object { ConvertTo-ImportId $_ })
        if ($ex -contains $r.Ds) { return $false }
        if ($r.Member -and $ex -contains $id) { return $false }
    }
    if (-not $select) { return $true }
    $sel = @($select -split ',' | ForEach-Object { ConvertTo-ImportId $_ })
    if ($sel -contains $r.Ds) { return $true }
    if ($r.Member -and $sel -contains $id) { return $true }
    return $false
}

function Get-ImportPlan([string]$root, [string]$select, [string]$exclude, [switch]$NoHost) {
    $rows, $hold, $map = Get-ImportRows $root
    $rows = Complete-ImportRowsLocal $rows $hold $root
    if ($NoHost) { $rows = Complete-ImportRowsLocalOnly $rows $map }
    else { $rows = Complete-ImportRowsHost $rows $map }
    return $rows, $map
}

# ------------------------------------------------------------------ stage
function Invoke-Stage([string]$select, [string]$exclude, [string]$to, [bool]$check) {
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }
    $root = $script:M.Root
    if ($check) {
        Require-Password
        Start-Logon
        $rows, $map = Get-ImportPlan $root $select $exclude
    } else {
        # no session: the plan comes from the folder and the manifest
        $rows, $map = Get-ImportPlan $root $select $exclude -NoHost
    }

    $nUp = 0; $nHeld = 0; $nSynced = 0; $nBlocked = 0; $nCreate = 0
    $createSeen = @{}
    foreach ($r in $rows) {
        if (-not (Test-ImportSelected $r $select $exclude)) { continue }
        switch ($r.State) {
            'upload'   { $nUp++; if ($r.DatasetState -eq 'create' -and -not $createSeen.ContainsKey($r.Ds)) { $createSeen[$r.Ds] = $true; $nCreate++ } }
            'modified' { $nUp++; if ($r.DatasetState -eq 'create' -and -not $createSeen.ContainsKey($r.Ds)) { $createSeen[$r.Ds] = $true; $nCreate++ } }
            'held'     { $nHeld++ }
            'ignored'  { $nHeld++ }
            'synced'   { $nSynced++ }
            default    { $nBlocked++ }
        }
    }

    if ($script:Json) {
        $items = @()
        foreach ($r in $rows) {
            if (-not (Test-ImportSelected $r $select $exclude)) { continue }
            $target = ''
            if ($r.Ds) { $target = $r.Ds; if ($r.Member) { $target = ('{0}({1})' -f $r.Ds, $r.Member) } }
            $mapped = ($r.Note -eq 'mapped')
            $items += ('{{"local":"{0}","target":"{1}","kind":"{2}","state":"{3}","dataset":"{4}","dcb":"{5}","mapped":{6},"suggest":"{7}"}}' -f `
                (ConvertTo-JsonEscape $r.Local), (ConvertTo-JsonEscape $target), $r.Kind, $r.State,
                $r.DatasetState, (ConvertTo-JsonEscape $r.Dcb), $mapped.ToString().ToLowerInvariant(),
                (ConvertTo-JsonEscape $r.Suggest))
        }
        Write-Output ('{{"root":"{0}","rows":[{1}]}}' -f (ConvertTo-JsonEscape (Get-MirrorRelativeRoot)), ($items -join ','))
        return
    }

    foreach ($r in $rows) {
        if (-not (Test-ImportSelected $r $select $exclude)) { continue }
        $mark = '[?]'
        switch ($r.State) {
            'upload'   { $mark = '[x]' }
            'modified' { $mark = '[x]' }
            'held'     { $mark = '[ ]' }
            'ignored'  { $mark = '[ ]' }
            'synced'   { $mark = '[=]' }
        }
        $target = $r.Local
        if ($r.Ds) { $target = $r.Ds; if ($r.Member) { $target = ('{0}({1})' -f $r.Ds, $r.Member) } }
        $extra = ''
        switch ($r.State) {
            'upload'   { $extra = ('-> {0} {1}' -f (Get-DatasetStateText $r.DatasetState), $r.Dcb) }
            'modified' { $extra = ('-> modified, {0} {1}' -f (Get-DatasetStateText $r.DatasetState), $r.Dcb) }
            'held'     { $extra = 'held' }
            'ignored'  { $extra = ('ignored - ' + $r.Note) }
            'synced'   { $extra = 'synced' }
            'unmapped' { $extra = ('unmapped{0}  [{1}]' -f $(if ($r.Suggest) { " (suggested: $($r.Suggest))" } else { '' }), $r.Note) }
            'collision'{ $extra = ('collision - {0}' -f $r.Note) }
            'binary'   { $extra = 'binary content, not uploaded' }
        }
        $baseName = Split-Path $r.Local -Leaf
        if ($r.Member -and ($r.Member -cne $baseName)) { $extra += (' (renamed from {0})' -f $baseName) }
        Write-Output ('{0} {1,-40} {2,-32} {3}' -f $mark, $r.Local, $target, $extra)
    }
    Write-Output ''
    if ($check) {
        Write-Output ('  {0} to upload ({1} dataset(s) to create), {2} held, {3} synced, {4} blocked' -f `
            $nUp, $nCreate, $nHeld, $nSynced, $nBlocked)
    } else {
        Write-Output ('  {0} to upload, {1} held, {2} synced, {3} blocked - host not checked (--check)' -f `
            $nUp, $nHeld, $nSynced, $nBlocked)
    }
}

# ------------------------------------------------------------------ upload
function Invoke-Upload([string]$select, [string]$exclude, [string]$to, [bool]$dryRun, [bool]$force) {
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }
    $root = $script:M.Root

    # nothing to do is decided from the folder: no session, no logon, no host traffic
    $probe, $null = Get-ImportPlan $root $select $exclude -NoHost
    $todo = @($probe | Where-Object { (Test-ImportSelected $_ $select $exclude) -and
                                      ($_.State -eq 'upload' -or $_.State -eq 'modified') })
    if ($todo.Count -eq 0) {
        if ($script:Json) { Write-Output '{"uploaded":0,"failed":0,"created":0,"skipped":0}' }
        else { Write-Output 'nothing to upload' }
        return
    }

    Require-Password
    Start-Logon
    $rows, $map = Get-ImportPlan $root $select $exclude

    $work = @()
    foreach ($r in $rows) {
        if (-not (Test-ImportSelected $r $select $exclude)) { continue }
        if ($r.State -eq 'upload' -or $r.State -eq 'modified') { $work += $r }
    }
    if ($work.Count -eq 0) {
        if ($script:Json) { Write-Output '{"uploaded":0,"failed":0,"created":0}' } else { Write-Output 'nothing to upload' }
        return
    }

    if ($dryRun) {
        foreach ($r in $work) {
            if ($r.DatasetState -eq 'create') { Write-Output ('would create {0}  ({1})' -f $r.Ds, $r.Dcb) }
            Write-Output ('would upload {0}' -f $r.Local)
        }
        return
    }

    # 1. datasets
    $created = 0
    $done = @{}
    foreach ($r in $work) {
        if ($r.DatasetState -ne 'create') { continue }
        if ($done.ContainsKey($r.Ds)) { continue }
        $done[$r.Ds] = $true
        $parts = $r.Dcb -split '\s+'
        $recfm = $parts[0]; $lrecl = $parts[1]; $blk = $parts[2]
        $dir = '10'
        if ($r.Dcb -match 'DIR (\d+)') { $dir = $Matches[1] }
        $space = '1,1'
        if ($r.Dcb -match 'TRACKS\(([0-9]+,[0-9]+)\)') { $space = $Matches[1] }
        $ps = ($r.Kind -eq 'PS')
        Write-Info ('alloc {0} ({1})' -f $r.Ds, $r.Dcb)
        if (-not (New-MvsDataset $r.Ds $recfm $lrecl $blk $space $dir $ps)) {
            Emit-Error ("upload: cannot create {0} ({1}) - nothing uploaded" -f $r.Ds, $script:S.LastError) 1
        }
        $created++
        if (-not $script:Json) { Write-Output ('created {0}' -f $r.Ds) }
    }

    # 2. files
    $uploaded = 0; $failed = 0
    $records = @()
    $total = $work.Count; $doneN = 0
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    foreach ($r in $work) {
        $doneN++
        Write-Progress2 'file' ('{0}/{1} {2}' -f $doneN, $total, $r.Local)
        if (Test-CancelRequested) {
            Write-Progress2 'cancel' ('stopped after {0}/{1} file(s)' -f ($doneN - 1), $total)
            $failed++
            break
        }
        $file = Join-Path $root $r.Local
        # the file is renamed to its member name only AFTER a successful upload: renaming
        # first leaves an empty or half-moved file behind when the transfer fails
        $baseName = Split-Path $r.Local -Leaf
        $newLocal = ''
        if ($r.Member -and ($r.Member -cne $baseName)) {
            $newLocal = $r.Local.Substring(0, $r.Local.Length - $baseName.Length) + $r.Member
        }
        $spec = $r.Ds; if ($r.Member) { $spec = ('{0}({1})' -f $r.Ds, $r.Member) }
        $twoPhase = ($r.Kind -eq 'MEM')
        # a file that came from the host is protected by its manifest hash (a conflict stops
        # it, exactly like sync); a brand-new local file has no expectation
        $expect = ''
        if ($r.State -eq 'modified') {
            $id = $r.Ds; if ($r.Member) { $id = $r.Ds + '/' + $r.Member }
            $rec = Find-ManifestFile $id
            if ($rec -and $rec.Sha -and $rec.Sha -ne '-') { $expect = $rec.Sha }
        }
        Write-Verbose2 ("upload: {0} -> {1}" -f $r.Local, $spec)
        try {
            $res = Send-FileGuarded $spec $file $expect $force $twoPhase
            if ($newLocal) {
                $newFile = Join-Path $root $newLocal
                try {
                    Move-Item -Force $file $newFile
                    if (-not (Test-Path $newFile) -or (Get-Item $newFile).Length -eq 0) { throw 'empty after rename' }
                    if (-not $script:Json) { Write-Output ('renamed {0} -> {1}' -f $r.Local, $newLocal) }
                    Add-Log ("renamed {0} -> {1}" -f $baseName, $r.Member)
                    $r.Local = $newLocal
                    $file = $newFile
                } catch {
                    Write-Info ("warning: uploaded {0}, could not rename the local file {1}" -f $r.Member, $baseName)
                }
            }
            $id = $r.Ds; $mem = '-'
            if ($r.Member) { $id = $r.Ds + '/' + $r.Member; $mem = $r.Member }
            $records += @{ Id = $id; Ds = $r.Ds; Member = $mem; Kind = $r.Kind
                           Sha = $res.Sha; Bytes = (Get-Item $file).Length; SyncedAt = $now }
            $uploaded++
            if (-not $script:Json) { Write-Output ('uploaded {0}' -f $r.Local) }
        } catch {
            $failed++
            Write-Info ('failed   {0} ({1})' -f $r.Local, $_.Exception.Message)
        }
    }

    # 3. record what landed
    if ($records.Count -gt 0) { Update-ManifestAfterUpload $records }

    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ uploaded = $uploaded; failed = $failed; created = $created }))
    } else {
        Write-Output ('uploaded {0}, failed {1}, datasets created {2}' -f $uploaded, $failed, $created)
    }
    if ($failed -gt 0) { throw (New-MvsError ("upload finished with {0} failure(s)" -f $failed) 7) }
}

function Update-ManifestAfterUpload($records) {
    $state = Read-MirrorManifest
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    foreach ($ds in ($records | ForEach-Object { $_.Ds } | Select-Object -Unique)) {
        $known = $false
        foreach ($d in $state.Datasets) { if ($d.Name -eq $ds) { $known = $true } }
        if ($known) { continue }
        $attrs = @{ Recfm = '-'; Lrecl = '-'; Blksize = '-'; Dsorg = 'PO'; Volser = '-' }
        $out = ''
        try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds) } catch { $out = '' }
        if ($out -match '--RECFM') {
            $a = Get-ListdsAttrs $out
            if ($a.Recfm) { $attrs.Recfm = $a.Recfm }
            if ($a.Lrecl) { $attrs.Lrecl = $a.Lrecl }
            if ($a.Blksize) { $attrs.Blksize = $a.Blksize }
            if ($a.Dsorg) { $attrs.Dsorg = $a.Dsorg }
            if ($a.Volser) { $attrs.Volser = $a.Volser }
        }
        $kind = 'PO'; if ($attrs.Dsorg -notmatch 'PO') { $kind = 'PS' }
        [void]$state.Datasets.Add(@{ Name = $ds; Kind = $kind; Recfm = $attrs.Recfm
                                     Lrecl = $attrs.Lrecl; Blksize = $attrs.Blksize; Volser = $attrs.Volser })
    }

    $byId = @{}
    foreach ($r in $records) { $byId[$r.Id] = $r }
    $kept = New-Object System.Collections.ArrayList
    foreach ($f in $state.Files) {
        $mem = $f.Member; if ($mem -eq '-') { $mem = '' }
        if ($byId.ContainsKey($f.Id)) { continue }
        [void]$kept.Add($f)
    }
    foreach ($r in $records) {
        $mem = $r.Member
        [void]$kept.Add(@{ Id = $r.Id; Ds = $r.Ds; Member = $mem; Kind = $r.Kind
                           Sha = $r.Sha; Bytes = $r.Bytes; SyncedAt = $now })
    }
    $state.Files = $kept
    Write-MirrorManifest $state
}
