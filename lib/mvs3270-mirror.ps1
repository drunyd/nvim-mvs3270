# mvs3270 project mirror - PowerShell implementation.
#
# Mirrors lib/mirror.sh behaviour and file format exactly: same manifest layout (one JSON
# record per line, so either implementation can read the other's), same commands, same
# exit codes (6 conflict, 7 partial). See docs/MIRROR.md.
#
# Mapping:  PDS -> directory named with the full dotted name, members -> files
#           SEQ -> file named with the dotted name
# Metadata: <root>/.mvs-mirror.json

# ------------------------------------------------------------------ state
$script:M = @{
    Root     = ''
    Manifest = ''
    Include  = @()
    Exclude  = @()
}

function Initialize-Mirror([string]$root) {
    if (-not $root) {
        $root = 'mvs'
        if ($env:MVS_MIRROR) { $root = $env:MVS_MIRROR }
    }
    if (-not [IO.Path]::IsPathRooted($root)) { $root = [IO.Path]::Combine((Get-Location).Path, $root) }
    $root = [IO.Path]::GetFullPath($root)
    $script:M.Root = $root
    $script:M.Manifest = [IO.Path]::Combine($root, '.mvs-mirror.json')
    if (-not (Test-Path $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
}

function Get-MirrorRelativeRoot {
    $cwd = (Get-Location).Path.TrimEnd('\', '/')
    $root = $script:M.Root.TrimEnd('\', '/')
    if ($root.StartsWith($cwd, [StringComparison]::OrdinalIgnoreCase)) {
        $rel = $root.Substring($cwd.Length).TrimStart('\', '/')
        if ($rel) { return $rel.Replace('\', '/') }
    }
    return $root
}

function Test-ManifestPresent { return (Test-Path $script:M.Manifest) }

# A project where nothing has been mirrored yet is not an error: an absent manifest is an empty
# mirror, and the first write creates it.
function Ensure-Manifest {
    if (Test-ManifestPresent) { return }
    if (-not $script:M.Manifest) { Initialize-Mirror '' }
    $empty = @{
        Root = (Get-MirrorRelativeRoot)
        Datasets = New-Object System.Collections.ArrayList
        Files    = New-Object System.Collections.ArrayList
        Skipped  = New-Object System.Collections.ArrayList
        Ignored  = New-Object System.Collections.ArrayList
        Backups  = New-Object System.Collections.ArrayList
        Plan     = New-Object System.Collections.ArrayList
    }
    Write-MirrorManifest $empty
    Add-Log ('created an empty manifest at ' + $script:M.Manifest)
}

function Assert-Manifest { Ensure-Manifest }

# ------------------------------------------------------------------ manifest
# The manifest is line-oriented on purpose: the bash side parses it with fixed patterns and
# no JSON library. Each record is one line that starts with {"name", {"id", {"skipped" or
# {"ignored" - the first key identifies the record type.
function Get-JsonField([string]$line, [string]$key) {
    $m = [regex]::Match($line, '"' + [regex]::Escape($key) + '"\s*:\s*"([^"]*)"')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Get-JsonNumber([string]$line, [string]$key) {
    $m = [regex]::Match($line, '"' + [regex]::Escape($key) + '"\s*:\s*([0-9]+)')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    return 0
}

function Read-MirrorManifest {
    $state = @{
        Root     = 'mvs'
        Datasets = New-Object System.Collections.ArrayList
        Files    = New-Object System.Collections.ArrayList
        Skipped  = New-Object System.Collections.ArrayList
        Ignored  = New-Object System.Collections.ArrayList
        Backups  = New-Object System.Collections.ArrayList
        Plan     = New-Object System.Collections.ArrayList
    }
    if (-not (Test-ManifestPresent)) { return $state }
    foreach ($line in (Get-Content -Path $script:M.Manifest -Encoding UTF8)) {
        $t = $line.Trim()
        if ($t.StartsWith('{"name"')) {
            [void]$state.Datasets.Add(@{
                Name    = (Get-JsonField $t 'name');  Kind = (Get-JsonField $t 'kind')
                Recfm   = (Get-JsonField $t 'recfm'); Lrecl = (Get-JsonField $t 'lrecl')
                Blksize = (Get-JsonField $t 'blksize'); Volser = (Get-JsonField $t 'volser') })
        } elseif ($t.StartsWith('{"id"') -and $t.Contains('"to": ')) {
            # a backup record, not a file (both start with {"id")
            if (-not $state.ContainsKey('Backups')) { $state['Backups'] = New-Object System.Collections.ArrayList }
            $ok = -not ($t -match '"ok":\s*false')
            [void]$state.Backups.Add(@{ Id = (Get-JsonField $t 'id'); To = (Get-JsonField $t 'to')
                                        At = (Get-JsonField $t 'at'); Job = (Get-JsonField $t 'job'); Ok = $ok })
        } elseif ($t.StartsWith('{"id"') -and $t.Contains('"target": ') -and $t.Contains('"want": ')) {
            if (-not $state.ContainsKey('Plan')) { $state['Plan'] = New-Object System.Collections.ArrayList }
            $want = $true;  if ($t -match '"want":\s*false') { $want = $false }
            $exists = $false; if ($t -match '"exists":\s*true') { $exists = $true }
            [void]$state.Plan.Add(@{ Id = (Get-JsonField $t 'id'); Target = (Get-JsonField $t 'target')
                                     Want = $want; At = (Get-JsonField $t 'at'); Exists = $exists })
        } elseif ($t.StartsWith('{"id"') -and $t.Contains('"ds": ')) {
            [void]$state.Files.Add(@{
                Id = (Get-JsonField $t 'id'); Ds = (Get-JsonField $t 'ds')
                Member = (Get-JsonField $t 'member'); Kind = (Get-JsonField $t 'kind')
                Sha = (Get-JsonField $t 'sha256'); Bytes = (Get-JsonNumber $t 'bytes')
                SyncedAt = (Get-JsonField $t 'synced_at') })
        } elseif ($t.StartsWith('{"skipped"')) {
            [void]$state.Skipped.Add(@{ Id = (Get-JsonField $t 'skipped'); Reason = (Get-JsonField $t 'reason') })
        } elseif ($t.StartsWith('{"ignored"')) {
            [void]$state.Ignored.Add(@{ Id = (Get-JsonField $t 'ignored'); Reason = (Get-JsonField $t 'reason') })
        }
    }
    return $state
}

# Host-side backups recorded by `backup`: id, target, when, job, ok.
function Read-MirrorBackups {
    $out = @()
    if (-not (Test-Path $script:M.Manifest)) { return $out }
    foreach ($line in (Get-Content -Path $script:M.Manifest -Encoding UTF8)) {
        if ($line -notmatch '"to": ' -or $line -notmatch '"at": ') { continue }
        $ok = $true
        if ($line -match '"ok":\s*false') { $ok = $false }
        $out += @{ Id = (Get-JsonField $line 'id'); To = (Get-JsonField $line 'to')
                   At = (Get-JsonField $line 'at'); Job = (Get-JsonField $line 'job'); Ok = $ok }
    }
    return $out
}

# the "to back up" list the panel keeps: id, target, want, when, exists
function Read-BackupPlan {
    $out = @()
    if (-not (Test-Path $script:M.Manifest)) { return $out }
    foreach ($line in (Get-Content -Path $script:M.Manifest -Encoding UTF8)) {
        if ($line -notmatch '"target": ' -or $line -notmatch '"want": ') { continue }
        $want = $true;  if ($line -match '"want":\s*false') { $want = $false }
        $exists = $false; if ($line -match '"exists":\s*true') { $exists = $true }
        $out += @{ Id = (Get-JsonField $line 'id'); Target = (Get-JsonField $line 'target')
                   Want = $want; At = (Get-JsonField $line 'at'); Exists = $exists }
    }
    return $out
}

function Save-BackupPlan($rows) {
    Ensure-Manifest          # a fresh project has no manifest yet; saving the list creates it
    $state = Read-MirrorManifest
    $list = New-Object System.Collections.ArrayList
    foreach ($r in $rows) { [void]$list.Add($r) }
    $state['Plan'] = $list
    Write-MirrorManifest $state
}

function Record-Backup([string]$id, [string]$to, [string]$job, [bool]$ok) {
    if (-not (Test-Path $script:M.Manifest)) { return }
    $state = Read-MirrorManifest
    $entry = @{ Id = $id; To = $to; At = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                Job = $job; Ok = $ok }
    if (-not $state.ContainsKey('Backups')) { $state['Backups'] = New-Object System.Collections.ArrayList }
    [void]$state.Backups.Add($entry)
    Write-MirrorManifest $state
}

function ConvertTo-JsonEscape([string]$s) {
    if (-not $s) { return '' }
    return ($s -replace '\\', '\\' -replace '"', '\"')
}

function Write-MirrorManifest($state) {
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('{')
    [void]$sb.AppendLine('  "version": 1,')
    [void]$sb.AppendLine(('  "root": "{0}",' -f (ConvertTo-JsonEscape (Get-MirrorRelativeRoot))))
    [void]$sb.AppendLine(('  "generated": "{0}",' -f $now))
    [void]$sb.AppendLine('  "datasets": [')

    $parts = @()
    foreach ($d in $state.Datasets) {
        $parts += ('    {{"name": "{0}", "kind": "{1}", "recfm": "{2}", "lrecl": "{3}", "blksize": "{4}", "volser": "{5}"}}' -f `
            (ConvertTo-JsonEscape $d.Name), (ConvertTo-JsonEscape $d.Kind), (ConvertTo-JsonEscape $d.Recfm),
            (ConvertTo-JsonEscape $d.Lrecl), (ConvertTo-JsonEscape $d.Blksize), (ConvertTo-JsonEscape $d.Volser))
    }
    if ($parts.Count -gt 0) { [void]$sb.AppendLine(($parts -join ",`n")) }
    [void]$sb.AppendLine('  ],')
    [void]$sb.AppendLine('  "files": [')

    $parts = @()
    foreach ($f in $state.Files) {
        $ts = $f.SyncedAt; if (-not $ts) { $ts = $now }
        $parts += ('    {{"id": "{0}", "ds": "{1}", "member": "{2}", "kind": "{3}", "sha256": "{4}", "bytes": {5}, "synced_at": "{6}"}}' -f `
            (ConvertTo-JsonEscape $f.Id), (ConvertTo-JsonEscape $f.Ds), (ConvertTo-JsonEscape $f.Member),
            (ConvertTo-JsonEscape $f.Kind), (ConvertTo-JsonEscape $f.Sha), [int]$f.Bytes, $ts)
    }
    if ($parts.Count -gt 0) { [void]$sb.AppendLine(($parts -join ",`n")) }
    [void]$sb.AppendLine('  ],')
    [void]$sb.AppendLine('  "skipped": [')

    $parts = @()
    foreach ($s in $state.Skipped) {
        $parts += ('    {{"skipped": "{0}", "reason": "{1}"}}' -f (ConvertTo-JsonEscape $s.Id), (ConvertTo-JsonEscape $s.Reason))
    }
    if ($parts.Count -gt 0) { [void]$sb.AppendLine(($parts -join ",`n")) }
    [void]$sb.AppendLine('  ],')
    if (-not $state.ContainsKey('Backups')) {
        $state['Backups'] = @(Read-MirrorBackups)
    }
    [void]$sb.AppendLine('  "ignored": [')

    $parts = @()
    foreach ($s in $state.Ignored) {
        $parts += ('    {{"ignored": "{0}", "reason": "{1}"}}' -f (ConvertTo-JsonEscape $s.Id), (ConvertTo-JsonEscape $s.Reason))
    }
    if ($parts.Count -gt 0) { [void]$sb.AppendLine(($parts -join ",`n")) }
    [void]$sb.AppendLine('  ],')
    [void]$sb.AppendLine('  "backups": [')

    $parts = @()
    foreach ($b in $state.Backups) {
        $okText = 'true'; if (-not $b.Ok) { $okText = 'false' }
        $parts += ('    {{"id": "{0}", "to": "{1}", "at": "{2}", "job": "{3}", "ok": {4}}}' -f `
            (ConvertTo-JsonEscape $b.Id), (ConvertTo-JsonEscape $b.To), $b.At, (ConvertTo-JsonEscape $b.Job), $okText)
    }
    if ($parts.Count -gt 0) { [void]$sb.AppendLine(($parts -join ",`n")) }
    [void]$sb.AppendLine('  ],')
    [void]$sb.AppendLine('  "backup_plan": [')

    $parts = @()
    if ($state.ContainsKey('Plan')) {
        foreach ($p in $state.Plan) {
            $wantText = 'true'; if (-not $p.Want) { $wantText = 'false' }
            $existText = 'false'; if ($p.Exists) { $existText = 'true' }
            $parts += ('    {{"id": "{0}", "target": "{1}", "want": {2}, "at": "{3}", "exists": {4}}}' -f `
                (ConvertTo-JsonEscape $p.Id), (ConvertTo-JsonEscape $p.Target), $wantText, $p.At, $existText)
        }
    }
    if ($parts.Count -gt 0) { [void]$sb.AppendLine(($parts -join ",`n")) }
    [void]$sb.AppendLine('  ]')
    [void]$sb.AppendLine('}')

    $tmp = $script:M.Manifest + '.tmp.' + $PID
    Write-TextFileLf $tmp $sb.ToString()
    Move-Item -Force $tmp $script:M.Manifest
    Add-Log ('manifest: ' + $script:M.Manifest)
}

function Find-ManifestFile([string]$id) {
    $state = Read-MirrorManifest
    foreach ($f in $state.Files) { if ($f.Id -eq $id) { return $f } }
    return $null
}

function Test-MirrorIgnored([string]$ds, [string]$member) {
    $state = Read-MirrorManifest
    foreach ($i in $state.Ignored) {
        if ($i.Id -eq $ds) { return $true }
        if ($member -and $i.Id -eq ($ds + '/' + $member)) { return $true }
    }
    return $false
}

function Get-MirrorLocalPath([string]$kind, [string]$ds, [string]$member) {
    if ($kind -eq 'MEM') { return [IO.Path]::Combine($script:M.Root, $ds, $member) }
    return [IO.Path]::Combine($script:M.Root, $ds)
}

# ------------------------------------------------------------------ content checks
# RECFM lies: ISPF profile members are RECFM=FB but binary. An ASCII transfer mangles them
# and the two-phase verify then fails, which looks like a plugin bug.
function Test-BinaryContent([string]$path) {
    if (-not (Test-Path $path)) { return $false }
    $bytes = Read-AllBytes $path
    if ($bytes.Length -eq 0) { return $false }
    $bad = 0
    foreach ($b in $bytes) {
        if ($b -eq 0) { return $true }                      # NUL: certainly binary
        if ($b -lt 32 -and $b -ne 9 -and $b -ne 10 -and $b -ne 13) { $bad++ }
        elseif ($b -gt 126) { $bad++ }
    }
    return (($bad * 100 / $bytes.Length) -gt 2)
}

function Test-MirrorBinaryRecfm([string]$recfm) {
    if (-not $recfm) { return $false }
    return ($recfm -match '^(U|VB|VBS)')
}

# ------------------------------------------------------------------ masks and selection
function Get-MaskLiteralBase([string]$mask) {
    $base = @()
    foreach ($q in ($mask -split '\.')) {
        if ($q -match '[*%?]') { break }
        $base += $q
    }
    return ($base -join '.')
}

function Convert-MaskToRegex([string]$mask) {
    $r = [regex]::Escape($mask)
    $r = $r -replace '\\\*', '.*'
    $r = $r -replace '%', '.'
    $r = $r -replace '\\\?', '.'
    return ('^' + $r + '$')
}

function Initialize-Selection([string]$include, [string]$exclude) {
    $script:M.Include = @()
    $script:M.Exclude = @()
    if ($include) { $script:M.Include = @($include -split ',' | Where-Object { $_ -ne '' }) }
    if ($exclude) { $script:M.Exclude = @($exclude -split ',' | Where-Object { $_ -ne '' }) }
}

function Test-Selected([string]$ds, [string]$member) {
    foreach ($x in $script:M.Exclude) {
        if ($x -eq $ds) { return $false }
        if ($member -and $x -eq ($ds + '/' + $member)) { return $false }
    }
    if ($script:M.Include.Count -eq 0) { return $true }
    foreach ($x in $script:M.Include) {
        if ($x -eq $ds) { return $true }
        if ($member -and $x -eq ($ds + '/' + $member)) { return $true }
    }
    return $false
}

# ------------------------------------------------------------------ LISTDS parsing
function Get-ListdsAttrs([string]$output) {
    $recfm = ''; $lrecl = ''; $blksize = ''; $dsorg = ''; $vol = ''
    $lines = $output -split "`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '--RECFM-LRECL-BLKSIZE-DSORG') {
            if ($i + 1 -lt $lines.Count) {
                $f = ($lines[$i + 1].Trim() -split '\s+')
                if ($f.Count -ge 4) { $recfm = $f[0]; $lrecl = $f[1]; $blksize = $f[2]; $dsorg = $f[3] }
                elseif ($f.Count -ge 1) { $recfm = $f[0] }
            }
        }
        if ($lines[$i] -match '--VOLUMES--' -and $i + 1 -lt $lines.Count) {
            $vol = $lines[$i + 1].Trim() -replace '\s', ''
        }
    }
    return @{ Recfm = $recfm; Lrecl = $lrecl; Blksize = $blksize; Dsorg = $dsorg; Volser = $vol }
}

function Get-ListdsMembers([string]$output) {
    $members = @()
    $seen = $false
    foreach ($l in ($output -split "`n")) {
        if ($l -match '--MEMBERS--') { $seen = $true; continue }
        if (-not $seen) { continue }
        $t = $l.Trim()
        if ($t -match '^[A-Z$#@][A-Z0-9$#@]{0,7}$') { $members += $t }
    }
    return $members
}

# ------------------------------------------------------------------ which
# Map a local file to an MVS name. Kept as a function returning an object (not printed
# text) so put/sync do not have to parse their own output; the bash side learned that the
# hard way (a --json run turned the id into a JSON blob).
function Resolve-MirrorPath([string]$path) {
    $full = [IO.Path]::GetFullPath($path)
    $root = $script:M.Root.TrimEnd('\', '/')
    $fullNorm = $full.Replace('\', '/')
    if (-not $fullNorm.StartsWith($root.Replace('\', '/') + '/', [StringComparison]::OrdinalIgnoreCase)) {
        return @{ Error = ("{0} is outside the mirror ({1})" -f $path, $root); Code = 2 }
    }
    $rel = $fullNorm.Substring($root.Replace('\', '/').Length + 1)
    $rec = Find-ManifestFile $rel
    if ($rec) {
        $member = $rec.Member
        if ($member -eq '-') { $member = '' }
        return @{ Id = $rec.Id; Ds = $rec.Ds; Member = $member; Kind = $rec.Kind; Tracked = $true }
    }
    if ($rel.Contains('/')) {
        $ds = $rel.Substring(0, $rel.LastIndexOf('/'))
        $member = $rel.Substring($rel.LastIndexOf('/') + 1)
        $state = Read-MirrorManifest
        $isPds = $false
        foreach ($d in $state.Datasets) { if ($d.Name -eq $ds -and $d.Kind -eq 'PO') { $isPds = $true } }
        if (-not $isPds) { return @{ Error = ("dataset {0} is not in the mirror manifest" -f $ds); Code = 3 } }
        $sha = ''
        $fresh = Read-MirrorManifest
        $rec = $fresh.Files | Where-Object { $_.Id -eq ($ds + '/' + $member) } | Select-Object -First 1
        if ($rec) { $sha = [string]$rec.Sha }
        return @{ Id = ($ds + '/' + $member); Ds = $ds; Member = $member; Kind = 'MEM'; Tracked = [bool]$rec; Sha = $sha }
    }
    return @{ Error = ("{0} is not part of the mirror manifest" -f $path); Code = 3 }
}

function Invoke-Which([string]$path, [string]$to) {
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }
    Assert-Manifest
    $r = Resolve-MirrorPath $path
    if ($r.Error) { Emit-Error ('which: ' + $r.Error) 3 }
    $sha = ''
    if ($r.ContainsKey('Sha')) { $sha = $r.Sha }
    if (-not $sha) {
        # the hash the manifest recorded: the guard for a put, and what "in sync" means
        $state = Read-MirrorManifest
        $rec = $state.Files | Where-Object { $_.Id -eq $r.Id } | Select-Object -First 1
        if ($rec) { $sha = [string]$rec.Sha }
    }
    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{
            id = $r.Id; ds = $r.Ds; member = $r.Member; kind = $r.Kind; tracked = [bool]$r.Tracked
            sha = $sha }))
    } else {
        $tag = 'new'; if ($r.Tracked) { $tag = 'tracked' }
        Write-Output ('{0}  {1}' -f $r.Id, $tag)
    }
}

# ------------------------------------------------------------------ export (bulk get)
function Invoke-Export([string]$mask, [string]$include, [string]$exclude, [string]$to,
                       [bool]$force, [bool]$listOnly) {
    Require-Password
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }
    if (-not $mask) { $mask = $env:MVS_MASK }
    if (-not $mask) { $mask = $script:ConfigMask }
    if (-not $mask) { $mask = $script:S.User }
    $mask = $mask.ToUpperInvariant()

    $base = Get-MaskLiteralBase $mask
    if (-not $base) { Emit-Error 'export: the mask must start with a literal qualifier (e.g. HERC01.*.JCL)' 2 }

    Start-Logon
    Initialize-Selection $include $exclude

    $names = @()
    if ($include) {
        # the client already picked: the ids say which datasets to visit
        $names = @($include -split ',' | ForEach-Object { ($_ -split '/')[0] } |
                   Where-Object { $_ } | Select-Object -Unique)
        Write-Verbose2 ('selection -> ' + ($names -join ' '))
    } elseif ($mask -match '[*%?]') {
        $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $base)
        $re = Convert-MaskToRegex $mask
        foreach ($n in (Get-DatasetNames $out)) { if ($n -match $re) { $names += $n } }
    } else {
        # exact name: LISTC LEVEL lists what is BELOW it, never the entry itself, so the
        # name is taken as given and LISTDS below decides whether it exists
        $names = @($mask)
    }

    $state = @{
        Root     = (Get-MirrorRelativeRoot)
        Datasets = New-Object System.Collections.ArrayList
        Files    = New-Object System.Collections.ArrayList
        Skipped  = New-Object System.Collections.ArrayList
        Ignored  = (Read-MirrorManifest).Ignored
    }

    $got = 0; $same = 0; $skipped = 0; $failed = 0; $consec = 0; $stop = $false; $drops = 0
    $maxFails = 3
    if ($env:MVS_MAX_XFER_FAILS -and [int]$env:MVS_MAX_XFER_FAILS -gt 0) { $maxFails = [int]$env:MVS_MAX_XFER_FAILS }
    $firstJson = $true
    if ($listOnly -and $script:Json) { Write-StdoutRaw ('{{"mask":"{0}","datasets":[' -f $mask) }

    $total = $names.Count; $doneN = 0
    foreach ($n in $names) {
        if ($stop) { break }
        $doneN++
        Write-Progress2 'dataset' ('{0}/{1} {2}' -f $doneN, $total, $n)
        if (Test-CancelRequested) {
            Write-Progress2 'cancel' ('stopped after {0}/{1} dataset(s)' -f ($doneN - 1), $total)
            $failed++
            break
        }
        # NB: do not skip on Test-Selected here - --select may name only members of this
        # dataset, and the list of members is not known before LISTDS.
        if (Test-MirrorIgnored $n '') { Write-Verbose2 ("skip {0} (forgotten)" -f $n); continue }

        $details = $null
        try { $details = Invoke-TsoCommand ("LISTDS '{0}' MEMBERS" -f $n) } catch { $failed++; if ($mask -eq $n) { Write-Info ("export: no dataset named {0}" -f $n) }; continue }
        if ($details -match 'NOT FOUND|NOT CATALOGED|IKJ56707I') {
            $failed++
            if ($mask -eq $n) { Write-Info ("export: no dataset named {0}" -f $n) }
            continue
        }
        $attrs = Get-ListdsAttrs $details
        $members = Get-ListdsMembers $details
        $kind = 'PS'
        if ($attrs.Dsorg -match 'PO') { $kind = 'PO' }

        if ($listOnly) {
            $sel = @()
            foreach ($mem in $members) {
                if (-not (Test-Selected $n $mem)) { continue }
                if (Test-MirrorIgnored $n $mem) { continue }
                $sel += $mem
            }
            if (-not (Test-Selected $n '') -and $sel.Count -eq 0) { continue }
            if ($script:Json) {
                if (-not $firstJson) { Write-StdoutRaw ',' }
                $firstJson = $false
                $mjson = ''
                if ($sel.Count -gt 0) { $mjson = (($sel | ForEach-Object { '"' + $_ + '"' }) -join ',') }
                $bin = 'false'; if (Test-MirrorBinaryRecfm $attrs.Recfm) { $bin = 'true' }
                Write-StdoutRaw ('{{"name":"{0}","kind":"{1}","recfm":"{2}","skipped":{3},"members":[{4}]}}' -f `
                    $n, $kind, $attrs.Recfm, $bin, $mjson)
            } else {
                if ($kind -eq 'PO') { Write-Output ('{0,-44} PO  {1,-3} {2} member(s)' -f $n, $attrs.Recfm, $sel.Count) }
                else { Write-Output ('{0,-44} PS  {1,-3}' -f $n, $attrs.Recfm) }
            }
            continue
        }

        # is anything under this dataset selected?
        $any = Test-Selected $n ''
        if (-not $any) { foreach ($mem in $members) { if (Test-Selected $n $mem) { $any = $true; break } } }
        if (-not $any) { continue }

        [void]$state.Datasets.Add(@{ Name = $n; Kind = $kind; Recfm = $attrs.Recfm; Lrecl = $attrs.Lrecl
                                     Blksize = $attrs.Blksize; Volser = $attrs.Volser })

        if (Test-MirrorBinaryRecfm $attrs.Recfm) {
            [void]$state.Skipped.Add(@{ Id = $n; Reason = ('recfm={0} (not text)' -f $attrs.Recfm) })
            $skipped++
            Write-Verbose2 ("skip {0}: RECFM={1}" -f $n, $attrs.Recfm)
            continue
        }

        if ($kind -eq 'PO') {
            $dir = [IO.Path]::Combine($script:M.Root, $n)
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            foreach ($mem in $members) {
                if (-not (Test-Selected $n $mem)) { continue }
                if (Test-MirrorIgnored $n $mem) { Write-Verbose2 ("skip {0}/{1} (forgotten)" -f $n, $mem); continue }
                $id = $n + '/' + $mem
                $local = Get-MirrorLocalPath 'MEM' $n $mem
                $tmp = New-TempPath
                try {
                    Transfer-Get ('{0}({1})' -f $n, $mem) $tmp
                    if (Test-BinaryContent $tmp) {
                        [void]$state.Skipped.Add(@{ Id = $id; Reason = 'binary content (not a text member)' })
                        $skipped++; Write-Verbose2 ("skip {0}: binary content" -f $id)
                        continue
                    }
                    $sha = Get-LocalHash $tmp
                    if ((Test-Path $local) -and -not $force -and ((Get-LocalHash $local) -eq $sha)) {
                        $same++; Write-Verbose2 ("same {0}" -f $id)
                    } else {
                        if (Test-Path $local) { Backup-LocalFile $id $local }
                        Move-Item -Force $tmp $local
                        $got++; Write-Verbose2 ("got {0}" -f $id)
                    }
                    [void]$state.Files.Add(@{ Id = $id; Ds = $n; Member = $mem; Kind = 'MEM'
                                              Sha = $sha; Bytes = (Get-Item $local).Length; SyncedAt = '' })
                    $consec = 0
                } catch {
                    $why = ($_.Exception.Message -replace "[\r\n]+", ' ')
                    if (Test-ConnectionLost $why) {
                        # that member cannot be fetched, but the rest can: reconnect and carry on
                        Write-Progress2 'fail' ('{0}: the host dropped the connection while sending it - skipped' -f $id)
                        [void]$state.Skipped.Add(@{ Id = $id; Reason = 'the host dropped the connection while sending this member' })
                        $failed++; $consec = 0; $drops++
                        Add-Log ('connection dropped while fetching {0} ({1}); reconnecting' -f $id, $why)
                        if (-not (Restart-Session-Safe)) {
                            Write-Progress2 'fail' 'stopping: could not reconnect'
                            $stop = $true
                        } elseif ($drops -ge 3) {
                            Write-Progress2 'fail' 'stopping: the connection was dropped 3 times'
                            $stop = $true
                        }
                    } else {
                        if ($why.Length -gt 120) { $why = $why.Substring(0, 120) }
                        Write-Progress2 'fail' ('{0}: {1}' -f $id, $why)
                        [void]$state.Skipped.Add(@{ Id = $id; Reason = ('transfer failed: ' + $why) })
                        $failed++; $consec++
                        if ($consec -ge $maxFails) {
                            Write-Progress2 'fail' ('stopping: {0} transfers failed in a row - the session looks stuck' -f $consec)
                            Add-Log ('stopping after {0} consecutive transfer failures' -f $consec)
                            $stop = $true
                        }
                    }
                } finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }
                if ($stop) { break }
            }
            if ($stop) { break }
        } else {
            $id = $n
            $local = Get-MirrorLocalPath 'PS' $n ''
            $tmp = New-TempPath
            try {
                try { Transfer-Get $n $tmp }
                catch {
                    $why = ($_.Exception.Message -replace "[\r\n]+", ' ')
                    if ($why.Length -gt 120) { $why = $why.Substring(0, 120) }
                    Write-Progress2 'fail' ('{0}: {1}' -f $id, $why)
                    [void]$state.Skipped.Add(@{ Id = $id; Reason = ('transfer failed: ' + $why) })
                    $failed++; $consec++
                    if ($consec -ge $maxFails) {
                        Write-Progress2 'fail' ('stopping: {0} transfers failed in a row - the session looks stuck' -f $consec)
                        Add-Log ('stopping after {0} consecutive transfer failures' -f $consec)
                        break
                    }
                    continue
                }
                if (Test-BinaryContent $tmp) {
                    [void]$state.Skipped.Add(@{ Id = $id; Reason = 'binary content (not a text dataset)' })
                    $skipped++
                } else {
                    $sha = Get-LocalHash $tmp
                    if ((Test-Path $local) -and -not $force -and ((Get-LocalHash $local) -eq $sha)) {
                        $same++
                    } else {
                        if (Test-Path $local) { Backup-LocalFile $id $local }
                        Move-Item -Force $tmp $local
                        $got++
                    }
                    [void]$state.Files.Add(@{ Id = $id; Ds = $n; Member = ''; Kind = 'PS'
                                              Sha = $sha; Bytes = (Get-Item $local).Length; SyncedAt = '' })
                    $consec = 0
                }
            } catch {
                $why = ($_.Exception.Message -replace "[\r\n]+", ' ')
                if (Test-ConnectionLost $why) {
                    Write-Progress2 'fail' ('{0}: the host dropped the connection while sending it - skipped' -f $id)
                    [void]$state.Skipped.Add(@{ Id = $id; Reason = 'the host dropped the connection while sending this dataset' })
                    $failed++; $drops++
                    if (-not (Restart-Session-Safe)) { Write-Progress2 'fail' 'stopping: could not reconnect'; $stop = $true }
                } else {
                    if ($why.Length -gt 120) { $why = $why.Substring(0, 120) }
                    Write-Progress2 'fail' ('{0}: {1}' -f $id, $why)
                    [void]$state.Skipped.Add(@{ Id = $id; Reason = ('transfer failed: ' + $why) })
                    $failed++; $consec++
                    if ($consec -ge $maxFails) {
                        Write-Progress2 'fail' ('stopping: {0} transfers failed in a row - the session looks stuck' -f $consec)
                        Add-Log ('stopping after {0} consecutive transfer failures' -f $consec)
                        $stop = $true
                    }
                }
            } finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }
        }
    }

    if ($listOnly) {
        if ($script:Json) { Write-StdoutRaw "]}`n" }
        return
    }

    # Nothing this run did not visit may vanish from the manifest, and a failed transfer must not
    # throw away the record of a copy we already have (that made `status` call good files failed,
    # and made the next export download everything again).
    $prev = Read-MirrorManifest
    $visitedDs = @{}; $gotIds = @{}
    foreach ($d in $state.Datasets) { $visitedDs[$d.Name] = $true }
    foreach ($f in $state.Files) { $gotIds[$f.Id] = $true }

    # 1. rescue: a transfer that failed for a member we already have is not a reason to forget it
    $rescued = 0
    foreach ($sk in @($state.Skipped)) {
        if (-not $sk.Reason.StartsWith('transfer failed')) { continue }
        if ($gotIds.ContainsKey($sk.Id)) { continue }
        $old = $prev.Files | Where-Object { $_.Id -eq $sk.Id } | Select-Object -First 1
        if (-not $old) { continue }
        $local = Get-MirrorLocalPath $old.Kind $old.Ds $old.Member
        if (-not (Test-Path $local)) { continue }
        [void]$state.Files.Add($old)
        [void]$state.Skipped.Remove($sk)
        Write-Progress2 'note' ('{0}: keeping the copy we already have (the transfer failed)' -f $sk.Id)
        $rescued++
    }
    if ($rescued -gt 0) { $failed = [Math]::Max(0, $failed - $rescued) }

    # 2. keep every previous record this run did not touch, matched by id
    $touched = @{}
    foreach ($f in $state.Files) { $touched[$f.Id] = $true }
    foreach ($sk in $state.Skipped) { $touched[$sk.Id] = $true }
    foreach ($d in $prev.Datasets) { if (-not $visitedDs.ContainsKey($d.Name)) { [void]$state.Datasets.Add($d) } }
    foreach ($f in $prev.Files) { if (-not $touched.ContainsKey($f.Id)) { [void]$state.Files.Add($f) } }
    foreach ($sk in $prev.Skipped) { if (-not $touched.ContainsKey($sk.Id)) { [void]$state.Skipped.Add($sk) } }

    Write-MirrorManifest $state

    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{
            mask = $mask; root = (Get-MirrorRelativeRoot); got = $got; same = $same
            skipped = $skipped; failed = $failed; manifest = $script:M.Manifest }))
    } else {
        Write-Output ('{0}: {1} downloaded, {2} unchanged, {3} skipped, {4} failed' -f `
            (Get-MirrorRelativeRoot), $got, $same, $skipped, $failed)
        if ($failed -gt 0) { Write-Info "see 'mvs log' for details" }
    }
    # tests run this in-process; the CLI exits
    if ($script:S.NoExit) { return $(if ($failed -gt 0) { 7 } else { 0 }) }
    if ($failed -gt 0) { exit 7 }
}

function Backup-LocalFile([string]$id, [string]$path) {
    try {
        $dir = Join-Path $script:S.CacheDir 'backups/local'
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
        $safe = $id -replace '/', '_'
        Copy-Item -Force $path (Join-Path $dir ('{0}.{1}' -f $safe, $stamp))
    } catch { }
}

# ------------------------------------------------------------------ status
function Invoke-MirrorStatus([bool]$remoteCheck, [string]$to = '') {
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }''
    Assert-Manifest
    Initialize-Selection '' ''
    $state = Read-MirrorManifest

    $clean = 0; $modified = 0; $missing = 0; $new = 0
    $rows = New-Object System.Collections.ArrayList

    foreach ($f in $state.Files) {
        $member = $f.Member
        if ($member -eq '-') { $member = '' }
        if (-not (Test-Selected $f.Ds $member)) { continue }
        $local = Get-MirrorLocalPath $f.Kind $f.Ds $member
        if (-not (Test-Path $local)) {
            $missing++; [void]$rows.Add(@{ State = 'missing'; Id = $f.Id })
        } else {
            $sha = Get-LocalHash $local
            if ($sha -eq $f.Sha) { $clean++ }
            else { $modified++; [void]$rows.Add(@{ State = 'modified'; Id = $f.Id }) }
        }
    }

    # untracked files inside mirrored PDS folders are new members
    foreach ($d in $state.Datasets) {
        if ($d.Kind -ne 'PO') { continue }
        $dir = [IO.Path]::Combine($script:M.Root, $d.Name)
        if (-not (Test-Path $dir)) { continue }
        foreach ($file in (Get-ChildItem -Path $dir -File)) {
            $id = $d.Name + '/' + $file.Name
            if (Find-ManifestFile $id) { continue }
            if (-not (Test-Selected $d.Name $file.Name)) { continue }
            $new++; [void]$rows.Add(@{ State = 'new'; Id = $id })
        }
    }

    if ($remoteCheck) { Write-Verbose2 'remote hash comparison is not implemented yet - local state only' }

    if ($script:Json) {
        # build the JSON by hand: ConvertTo-Json cannot append an array to an object, and
        # the plugin needs "files" (an empty list made :MvsSync report "nothing to push")
        $items = @()
        foreach ($r in $rows) {
            $items += ('{{"state":"{0}","id":"{1}"}}' -f $r.State, (ConvertTo-JsonEscape $r.Id))
        }
        $json = ('{{"clean":{0},"modified":{1},"missing":{2},"new":{3},"files":[{4}]}}' -f `
            $clean, $modified, $missing, $new, ($items -join ','))
        Write-Output $json
    } else {
        foreach ($r in $rows) { Write-Output ('{0,-9} {1}' -f $r.State, $r.Id) }
        Write-Output ('{0} clean, {1} modified, {2} missing, {3} new' -f $clean, $modified, $missing, $new)
        if (($modified + $missing + $new) -gt 0) { Write-Info ('push them with: mvs sync') }
    }
}

# ------------------------------------------------------------------ put (single file)
function Invoke-MirrorPut([string]$path, [bool]$force, [bool]$dryRun, [string]$to = '') {
    if (-not (Test-Path $path)) { Emit-Error ("put: no such file {0}" -f $path) 2 }
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }''
    Assert-Manifest
    $r = Resolve-MirrorPath $path
    if ($r.Error) { Emit-Error ('put: ' + $r.Error) 3 }

    $expect = ''
    $rec = Find-ManifestFile $r.Id
    if ($rec) { $expect = $rec.Sha }
    if ($expect -eq '-') { $expect = '' }

    if ($dryRun) {
        $e = 'none'; if ($expect) { $e = $expect }
        Write-Output ('would put {0} ({1}, expect {2})' -f $r.Id, $r.Kind, $e)
        return
    }

    Require-Password
    Start-Logon
    $two = $false
    if ($r.Kind -eq 'MEM') { $two = $true }
    $spec = $r.Id
    if ($r.Kind -eq 'MEM') { $spec = ($r.Ds + '(' + $r.Member + ')') }

    $result = Send-FileGuarded $spec $path $expect $force $two
    Update-ManifestAfterPut $r.Id $r.Ds $r.Member $r.Kind $result.Sha (Get-Item $path).Length

    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ put = $r.Id; from = $path
            bytes = (Get-Item $path).Length; sha256 = $result.Sha; mode = $result.Mode }))
    } else {
        Write-Output ('put {0} ({1} bytes, {2})' -f $r.Id, (Get-Item $path).Length, $result.Mode)
    }
}

function Update-ManifestAfterPut([string]$id, [string]$ds, [string]$member, [string]$kind, [string]$sha, [long]$bytes) {
    $state = Read-MirrorManifest
    $now = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $found = $false
    foreach ($f in $state.Files) {
        if ($f.Id -eq $id) { $f.Sha = $sha; $f.Bytes = $bytes; $f.SyncedAt = $now; $found = $true }
    }
    if (-not $found) {
        [void]$state.Files.Add(@{ Id = $id; Ds = $ds; Member = $member; Kind = $kind
                                  Sha = $sha; Bytes = $bytes; SyncedAt = $now })
    }
    Write-MirrorManifest $state
}

# ------------------------------------------------------------------ sync (bulk put)
function Invoke-MirrorSync([string]$include, [string]$exclude, [bool]$force, [bool]$dryRun) {
    Initialize-Mirror ''
    Assert-Manifest
    Initialize-Selection $include $exclude
    $state = Read-MirrorManifest

    $work = New-Object System.Collections.ArrayList
    foreach ($f in $state.Files) {
        $member = $f.Member
        if ($member -eq '-') { $member = '' }
        if (-not (Test-Selected $f.Ds $member)) { continue }
        $local = Get-MirrorLocalPath $f.Kind $f.Ds $member
        if (-not (Test-Path $local)) { Write-Verbose2 ("missing locally, skipping {0}" -f $f.Id); continue }
        if ((Get-LocalHash $local) -eq $f.Sha) { continue }
        [void]$work.Add(@{ Id = $f.Id; Ds = $f.Ds; Member = $member; Kind = $f.Kind
                           Local = $local; Sha = $f.Sha })
    }
    foreach ($d in $state.Datasets) {
        if ($d.Kind -ne 'PO') { continue }
        $dir = [IO.Path]::Combine($script:M.Root, $d.Name)
        if (-not (Test-Path $dir)) { continue }
        foreach ($file in (Get-ChildItem -Path $dir -File)) {
            $id = $d.Name + '/' + $file.Name
            if (Find-ManifestFile $id) { continue }
            if (-not (Test-Selected $d.Name $file.Name)) { continue }
            [void]$work.Add(@{ Id = $id; Ds = $d.Name; Member = $file.Name; Kind = 'MEM'
                               Local = $file.FullName; Sha = '' })
        }
    }

    if ($work.Count -eq 0) {
        if ($script:Json) { Write-Output '{"pushed":0,"failed":0,"conflicts":0}' }
        else { Write-Output 'nothing to push' }
        return
    }
    if ($dryRun) {
        foreach ($w in $work) { Write-Output ('would push {0}' -f $w.Id) }
        return
    }

    Require-Password
    Start-Logon

    $pushed = 0; $failed = 0; $conflicts = 0
    $total = $work.Count; $doneN = 0
    foreach ($w in $work) {
        $doneN++
        Write-Progress2 'file' ('{0}/{1} {2}' -f $doneN, $total, $w.Id)
        if (Test-CancelRequested) {
            Write-Progress2 'cancel' ('stopped after {0}/{1} file(s)' -f ($doneN - 1), $total)
            $failed++
            break
        }
        $spec = $w.Id
        if ($w.Kind -eq 'MEM') { $spec = ($w.Ds + '(' + $w.Member + ')') }
        $two = ($w.Kind -eq 'MEM')
        try {
            $res = Send-FileGuarded $spec $w.Local $w.Sha $force $two
            $pushed++
            Update-ManifestAfterPut $w.Id $w.Ds $w.Member $w.Kind $res.Sha (Get-Item $w.Local).Length
            if (-not $script:Json) { Write-Output ('pushed {0}' -f $w.Id) }
        } catch {
            $code = 1
            if ($_.Exception.Data.Contains('mvsCode')) { $code = [int]$_.Exception.Data['mvsCode'] }
            if ($code -eq 6) { $conflicts++ } else { $failed++ }
            Write-Info ('failed {0} ({1})' -f $w.Id, $_.Exception.Message)
        }
    }

    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ pushed = $pushed; failed = $failed; conflicts = $conflicts }))
    } else {
        Write-Output ('pushed {0}, failed {1}, conflicts {2}' -f $pushed, $failed, $conflicts)
    }
    # tests (and the healthcheck) embed this in-process; the CLI exits
    if ($script:S.NoExit) {
        if ($failed -gt 0) { return 7 }
        if ($conflicts -gt 0) { return 6 }
        return 0
    }
    if ($conflicts -gt 0) { exit 6 }
    if ($failed -gt 0) { exit 7 }
}

# ------------------------------------------------------------------ forget
# An id is a dataset name or DS/MEMBER - nothing else may become a filesystem path.
function Test-MirrorId([string]$id) {
    if (-not $id) { return $false }
    return ($id -match '^[A-Z@#$][A-Z0-9@#$]{0,7}(\.[A-Z@#$][A-Z0-9@#$]{0,7})*(/[A-Z0-9@#$]{1,8})?$')
}

# Where a delete would actually happen: the directory of the target, with symlinks resolved.
# [IO.Path]::Combine returns the *second* argument when it is rooted, so an absolute id would
# otherwise name a path anywhere on the machine.
function Test-InsideMirror([string]$id) {
    $rootFull = [IO.Path]::GetFullPath($script:M.Root)
    $sep = [IO.Path]::DirectorySeparatorChar
    $rel = $id -replace '/', $sep
    $full = [IO.Path]::GetFullPath([IO.Path]::Combine($rootFull, $rel))
    $dir = [IO.Path]::GetDirectoryName($full)
    if (-not $dir) { return $false }
    if ($dir -eq $rootFull) { return $true }
    return $dir.StartsWith($rootFull + $sep)
}

function Invoke-MirrorForget([string[]]$items, [bool]$keepLocal, [bool]$ignore, [bool]$dryRun, [string]$to = '') {
    if ($to) { Initialize-Mirror $to } else { Initialize-Mirror '' }''
    Assert-Manifest
    if (-not $items -or $items.Count -eq 0) { Emit-Error 'usage: forget <id|path>... [--keep-local] [--no-ignore]' 2 }

    $ids = @()
    foreach ($a in $items) {
        $id = ''
        if (Test-Path $a) {
            $r = Resolve-MirrorPath $a
            if (-not $r.Error) { $id = $r.Id }
        }
        if (-not $id) {
            $v = $a.ToUpperInvariant().Trim()
            if ($v -match '^(.+)\((.+)\)$') { $id = $Matches[1] + '/' + $Matches[2] }
            else { $id = $v }
        }
        if (-not $id) { Emit-Error ("forget: cannot resolve {0}" -f $a) 3 }
        if (-not (Test-MirrorId $id)) {
            Emit-Error ("forget: '{0}' is not a dataset or member of the mirror" -f $a) 2
        }
        if (-not (Test-InsideMirror $id)) {
            Emit-Error ("forget: refusing to touch '{0}' - it resolves outside {1}" -f $a, $script:M.Root) 2
        }
        $ids += $id
    }

    $state = Read-MirrorManifest
    $keepDs = New-Object System.Collections.ArrayList
    foreach ($d in $state.Datasets) { if ($ids -notcontains $d.Name) { [void]$keepDs.Add($d) } }
    $keepFiles = New-Object System.Collections.ArrayList
    foreach ($f in $state.Files) {
        if ($ids -contains $f.Ds) { continue }
        if ($ids -contains $f.Id) { continue }
        [void]$keepFiles.Add($f)
    }

    $reason = 'forgotten'
    if ($keepLocal) { $reason = 'forgotten (local copy kept)' }
    if ($ignore) {
        foreach ($id in $ids) {
            $exists = $false
            foreach ($i in $state.Ignored) { if ($i.Id -eq $id) { $exists = $true } }
            if (-not $exists) { [void]$state.Ignored.Add(@{ Id = $id; Reason = $reason }) }
        }
    }

    if ($dryRun) {
        foreach ($id in $ids) { Write-Output ('would forget {0}' -f $id) }
        return
    }

    $removed = 0
    if (-not $keepLocal) {
        foreach ($id in $ids) {
            if ($id.Contains('/')) {
                $p = [IO.Path]::Combine($script:M.Root, ($id -replace '/', '\'))
                if (Test-Path $p) { Remove-Item -Force $p; $removed++ }
            } else {
                $p = [IO.Path]::Combine($script:M.Root, $id)
                if (Test-Path $p) { Remove-Item -Recurse -Force $p; $removed++ }
            }
        }
    }

    $state.Datasets = $keepDs
    $state.Files = $keepFiles
    Write-MirrorManifest $state

    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ forgotten = $ids.Count; removed = $removed; ignored = $ignore }))
    } else {
        $tail = ''
        if ($ignore) { $tail = ', now ignored by export' }
        Write-Output ('forgot {0} item(s), removed {1} local file(s){2}' -f $ids.Count, $removed, $tail)
        if ($keepLocal) { Write-Info 'note: the local copies are still there - sync would treat a kept member as a new file' }
    }
}
