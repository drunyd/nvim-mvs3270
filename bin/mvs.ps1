# mvs - talk to an MVS/TK4- system through s3270/wc3270 (IND$FILE + TSO screen scraping).
# Windows/PowerShell implementation of bin/mvs; the interface is identical (docs/CLI.md).
#
#   mvs.ps1 [options] <command> [args]
#
# Windows PowerShell 5.1 compatible.

$ErrorActionPreference = 'Stop'

# Locate the session library relative to *this file* (never the current directory),
# and say clearly what is wrong if the checkout is incomplete or stale.
if (-not $PSScriptRoot) {
    [Console]::Error.WriteLine('mvs.ps1: cannot determine the script folder ($PSScriptRoot is empty); run it from a file, e.g. pwsh -File .\bin\mvs.ps1')
    exit 2
}
$root = Split-Path -Parent $PSScriptRoot
# The library lives next to bin\ in lib\. The plain name "session.ps1" gets quarantined
# by some antivirus products (it is a classic infostealer filename), so the canonical
# name is mvs3270-core.ps1; the older names are still accepted for compatibility.
$libCandidates = @('mvs3270-core.ps1', 'mvs-session.ps1', 'session.ps1')
$sessionLib = $null
foreach ($cand in $libCandidates) {
    $probe = Join-Path (Join-Path $root 'lib') $cand
    if (Test-Path -LiteralPath $probe) { $sessionLib = $probe; break }
}
if (-not $sessionLib) {
    [Console]::Error.WriteLine(("mvs.ps1: cannot find the session library (looked for {0} in {1})" -f ($libCandidates -join ', '), (Join-Path $root 'lib')))
    [Console]::Error.WriteLine(("  the checkout looks incomplete, or an antivirus removed the file - run 'git pull --tags' and consider excluding {0}" -f $root))
    exit 2
}
. $sessionLib

$script:Json = ($env:MVS_JSON -eq '1')
$script:TwoPhase = $false
$script:ExpectHash = ''
$script:Force = $false
$script:ConfigFile = ''

function Show-Usage {
    @'
usage: mvs.ps1 [options] <command> [args]

commands:
  health                  check host/emulator/logon, print a one-line status
  list [mask]             list datasets matching a mask (HERC01.*.JCL, HERC01.T*)
  members <ds>            list members of a partitioned dataset
  info <ds>               DCB attributes + volume
  read <ds(member)> [out] download a member ('-' = stdout)
  write <ds(member)> <file> [--two-phase] [--expect-hash H] [--force]
  hash <ds(member)>       sha256 of the host copy
  delete <ds(member)>     delete a member
  tso "<command>"         run a TSO command, print its (paged) output
  submit <file.jcl>       submit a JCL deck through the 3505 card reader
  console "<command>"     MVS console command via the Hercules HTTP console
  log [lines]             diagnostics of the last run + recent host messages

options:
  --json                  JSON output
  --user/--pass           TSO credentials
  --host/--port/--http    connection
  --model N               3270 model (default 4)
  --attach PORT           drive an existing emulator script port (one TSO session per userid)
  --config FILE           read key = value settings (.mvs3270)
  --emulator NAME         s3270 (default) or wc3270 / full path
  --verbose / --quiet
exit: 0 ok | 1 error | 2 usage | 3 auth/in-use | 4 host unreachable | 5 transfer failed | 6 conflict
'@ | Write-Output
}

# ------------------------------------------------------------------ helpers
function ConvertTo-JsonCompact($obj) { return ($obj | ConvertTo-Json -Compress -Depth 6) }

function Emit-Error([string]$message, [int]$code) {
    Write-Diag $message
    [Console]::Error.WriteLine($message)
    [Console]::Error.WriteLine(('details: mvs.ps1 log'))
    exit $code
}

function Require-Password {
    if ($script:S.Attach -gt 0) { return }
    if ($script:S.Pass -and $script:S.Pass -ne '') { return }
    if ([Console]::IsInputRedirected) {
        Emit-Error 'no password: set MVS_PASS or pass --pass' 3
    }
    $sec = Read-Host -AsSecureString ("TSO password for {0}" -f $script:S.User)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $script:S.Pass = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Get-NormalizedText([string]$path) {
    $bytes = [IO.File]::ReadAllBytes($path)
    $text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)   # latin1: byte-preserving
    return ($text -replace "`r`n", "`n" -replace "`r", "`n")
}

function Write-TextFileLf([string]$path, [string]$text) {
    if (-not $text.EndsWith("`n")) { $text += "`n" }
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}

function New-TempPath { return [IO.Path]::Combine([IO.Path]::GetTempPath(), 'mvs' + [Guid]::NewGuid().ToString('N') + '.tmp') }

function Wildcard-ToRegex([string]$mask) {
    # `*` = any run of characters, `%` and `?` = one character. Escaping first and then
    # rewriting the escaped star (the previous version) produced a regex that matched
    # nothing, so build it character by character.
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('^')
    foreach ($ch in $mask.ToCharArray()) {
        if ($ch -eq '*') { [void]$sb.Append('.*') }
        elseif ($ch -eq '%' -or $ch -eq '?') { [void]$sb.Append('.') }
        else { [void]$sb.Append([regex]::Escape([string]$ch)) }
    }
    [void]$sb.Append('$')
    return $sb.ToString()
}

function Get-DatasetNames([string]$output) {
    $names = New-Object System.Collections.ArrayList
    foreach ($line in ($output -split "`n")) {
        $m = [regex]::Match($line, '^\s*(NONVSAM|ALIAS|CLUSTER|GDG|PATH)\s+-+\s+(\S+)')
        if ($m.Success) { [void]$names.Add($m.Groups[2].Value) }
    }
    return $names.ToArray()
}

function Get-MemberNames([string]$output) {
    $names = New-Object System.Collections.ArrayList
    $inList = $false
    foreach ($line in ($output -split "`n")) {
        if ($line -match '--MEMBERS--') { $inList = $true; continue }
        if (-not $inList) { continue }
        if ($line -match '^\s*([A-Z$#@][A-Z0-9$#@]{0,7})\s*$') { [void]$names.Add($Matches[1]) }
    }
    return $names.ToArray()
}

# ------------------------------------------------------------------ commands
function Invoke-Health {
    Require-Password
    $t0 = Get-Date
    $status = 'ok'
    try { Start-Logon } catch { $status = 'login-failed'; $err = $_.Exception.Message }
    $ms = [int]((Get-Date) - $t0).TotalMilliseconds
    if ($script:Json) {
        $obj = [ordered]@{ host = $script:S.Host; port = $script:S.Port; user = $script:S.User
                           model = $script:S.Model; status = $status; ms = $ms
                           mode = $(if ($script:S.Attached) { 'attach' } else { 'worker' }) }
        if ($err) { $obj.error = $err }
        Write-Output (ConvertTo-JsonCompact $obj)
    } else {
        $where = if ($script:S.Attached) { "attach:$($script:S.Attach)" } else { 'worker' }
        Write-Output ("{0}@{1}:{2} model {3}: {4} ({5}s, {6})" -f $script:S.User, $script:S.Host,
            $script:S.Port, $script:S.Model, $status, [math]::Round($ms / 1000), $where)
    }
    if ($status -ne 'ok') { exit 3 }
}

function Invoke-List([string]$mask) {
    Require-Password
    if (-not $mask) { $mask = $script:S.User }
    $mask = $mask.ToUpperInvariant()
    $base = ''
    foreach ($q in ($mask -split '\.')) {
        if ($q -match '[*%?]') { break }
        if ($base -eq '') { $base = $q } else { $base = $base + '.' + $q }
    }
    if ($base -eq '') { Emit-Error 'list: the mask must start with a literal qualifier (e.g. HERC01.*.JCL)' 2 }

    $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $base)
    $names = Get-DatasetNames $out
    if ($mask -match '[*%?]') {
        $rx = Wildcard-ToRegex $mask
        $names = @($names | Where-Object { $_ -match $rx })
    }
    if ($script:Json) {
        $items = @()
        foreach ($n in $names) { $items += [ordered]@{ kind = 'NONVSAM'; name = $n } }
        Write-Output (ConvertTo-JsonCompact @($items))
    } else {
        if ($names.Count -eq 0) { Write-Output "(no datasets match $mask)" } else { $names | ForEach-Object { Write-Output $_ } }
    }
}

function Invoke-Members([string]$ds) {
    Require-Password
    $out = Invoke-TsoCommand ("LISTDS '{0}' MEMBERS" -f $ds)
    $names = Get-MemberNames $out
    if ($script:Json) {
        $items = @()
        foreach ($n in $names) { $items += [ordered]@{ kind = 'MEMBER'; name = $n } }
        Write-Output (ConvertTo-JsonCompact @($items))
    } else {
        if ($names.Count -eq 0) { Write-Output '(no members)' } else { $names | ForEach-Object { Write-Output $_ } }
    }
}

function Invoke-Info([string]$ds) {
    Require-Password
    $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds)
    $lines = $out -split "`n"
    $recfm = ''; $lrecl = ''; $blksize = ''; $dsorg = ''; $vol = ''
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match 'RECFM') {
            $f = ($lines[$i + 1] -split '\s+') | Where-Object { $_ -ne '' }
            if ($f.Count -ge 4) { $recfm = $f[0]; $lrecl = $f[1]; $blksize = $f[2]; $dsorg = $f[3] }
        }
        if ($lines[$i] -match '--VOLUMES--') { $vol = $lines[$i + 1].Trim() }
    }
    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ name = $ds; recfm = $recfm; lrecl = $lrecl
            blksize = $blksize; dsorg = $dsorg; volser = $vol }))
    } else {
        Write-Output ("{0,-44} RECFM={1,-3} LRECL={2,-5} BLKSIZE={3,-6} DSORG={4,-3} VOL={5}" -f $ds, $recfm, $lrecl, $blksize, $dsorg, $vol)
    }
}

function Invoke-Read([string]$spec, [string]$outFile) {
    Require-Password
    Start-Logon
    $tmp = New-TempPath
    try {
        Transfer-Get $spec $tmp
        $text = Get-NormalizedText $tmp
        if ($outFile -and $outFile -ne '-') {
            Write-TextFileLf $outFile $text
            Write-Info ("wrote {0}" -f $outFile)
        } else {
            Write-StdoutRaw $text
        }
    } catch {
        Emit-Error ("transfer failed: {0}" -f $_.Exception.Message) 5
    } finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }
}

function Invoke-Write([string]$spec, [string]$file, [bool]$twoPhase, [string]$expectHash, [bool]$force) {
    Require-Password
    if (-not (Test-Path $file)) { Emit-Error ("cannot read {0}" -f $file) 2 }
    $normalized = New-TempPath
    Write-TextFileLf $normalized (Get-NormalizedText $file)
    $localHash = Get-LocalHash $normalized

    Start-Logon
    $backupFile = ''

    # conflict guard
    $hasRemote = $false
    if (-not $force -and $expectHash) {
        $remoteHash = $null
        try { $remoteHash = Get-RemoteHash $spec } catch { $remoteHash = $null }
        if ($remoteHash) {
            $hasRemote = $true
            if ($remoteHash -ne $expectHash.ToLowerInvariant()) {
                Remove-Item -Force $normalized -ErrorAction SilentlyContinue
                $msg = ("conflict: {0} changed on the host (expected {1}, actual {2})" -f $spec, $expectHash, $remoteHash)
                if ($script:Json) {
                    Write-Output (ConvertTo-JsonCompact ([ordered]@{ error = 'conflict'; name = $spec
                        expected = $expectHash; actual = $remoteHash }))
                }
                Write-Diag $msg
                [Console]::Error.WriteLine($msg)
                exit 6
            }
        } else {
            Remove-Item -Force $normalized -ErrorAction SilentlyContinue
            Emit-Error ("conflict: {0} does not exist on the host (nothing to overwrite)" -f $spec) 6
        }
    } else {
        try { $null = Get-RemoteHash $spec; $hasRemote = $true } catch { $hasRemote = $false }
    }

    # backup of what we are about to replace
    if ($hasRemote) {
        try {
            $dir = Join-Path $script:S.CacheDir ('backups/{0}/{1}' -f $script:S.Host, $script:S.User)
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            $safe = ($spec -replace '[()]', '_')
            $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
            $backupFile = Join-Path $dir ('{0}.{1}.{2}' -f $safe, $stamp, (Get-RemoteHash $spec).Substring(0, 12))
            $tmpBackup = New-TempPath
            Transfer-Get $spec $tmpBackup
            Copy-Item -Force $tmpBackup $backupFile
            Remove-Item -Force $tmpBackup -ErrorAction SilentlyContinue
        } catch { $backupFile = '' }
    }

    $mode = 'direct'
    try {
        if ($twoPhase) {
            $mode = 'two-phase'
            $suffix = ([Guid]::NewGuid().ToString('N')).Substring(0, 6).ToUpperInvariant()
            $tempMember = 'M' + $suffix
            $bakMember = 'B' + ([Guid]::NewGuid().ToString('N')).Substring(0, 6).ToUpperInvariant()
            $ds = ($spec -split '\(')[0]
            $tempSpec = '{0}({1})' -f $ds, $tempMember
            Transfer-Put $tempSpec $normalized

            $verify = $null
            try { $verify = Get-RemoteHash $tempSpec } catch { $verify = $null }
            if ($verify -ne $localHash) {
                try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $tempSpec) } catch { }
                Emit-Error ("two-phase write failed: uploaded copy does not match {0}" -f $file) 5
            }

            if ($hasRemote) {
                $r = Invoke-TsoCommand ("RENAME '{0}' '{1}({2})'" -f $spec, $ds, $bakMember)
                if ($r -match 'ALREADY EXISTS|NOT FOUND|INVALID|NOT AUTHORIZED') {
                    try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $tempSpec) } catch { }
                    Emit-Error ("two-phase write failed: cannot create backup member ({0})" -f $r) 5
                }
            }
            $r = Invoke-TsoCommand ("RENAME '{0}' '{1}'" -f $tempSpec, $spec)
            if ($r -match 'ALREADY EXISTS|NOT FOUND|INVALID|NOT AUTHORIZED') {
                if ($hasRemote) { $null = Invoke-TsoCommand ("RENAME '{0}({1})' '{2}'" -f $ds, $bakMember, $spec) }
                try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $tempSpec) } catch { }
                Emit-Error ("two-phase write failed: rename failed ({0})" -f $r) 5
            }
            if ($hasRemote) { try { $null = Invoke-TsoCommand ("DELETE '{0}({1})'" -f $ds, $bakMember) } catch { } }
        } else {
            Transfer-Put $spec $normalized
        }
    } catch {
        Emit-Error ("transfer failed: {0}" -f $_.Exception.Message) 5
    } finally {
        Remove-Item -Force $normalized -ErrorAction SilentlyContinue
    }

    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ written = $spec; from = $file
            bytes = (Get-Item $file).Length; sha256 = $localHash; mode = $mode }))
    } else {
        Write-Output ("wrote {0} ({1} bytes, {2})" -f $spec, (Get-Item $file).Length, $mode)
    }
}

function Invoke-Hash([string]$spec) {
    Require-Password
    Start-Logon
    try {
        $sha = Get-RemoteHash $spec
        if ($script:Json) {
            Write-Output (ConvertTo-JsonCompact ([ordered]@{ name = $spec; sha256 = $sha }))
        } else { Write-Output ("{0}  {1}" -f $sha, $spec) }
    } catch { Emit-Error ("cannot read {0}: {1}" -f $spec, $_.Exception.Message) 5 }
}

function Invoke-Delete([string]$spec) {
    Require-Password
    $out = Invoke-TsoCommand ("DELETE '{0}'" -f $spec)
    $positive = ($out -match 'MEMBER\s+\S+\s+DELETED|ENTRY.*DELETED')
    $negative = ($out -match 'NOT DELETED|NOT FOUND|LASTCC=[1-9]')
    if ($positive -and -not $negative) {
        if ($script:Json) { Write-Output (ConvertTo-JsonCompact ([ordered]@{ deleted = $spec })) }
        else { Write-Output ("deleted {0}" -f $spec) }
    } else {
        Write-Diag ("delete failed: {0}" -f $out)
        [Console]::Error.WriteLine($out)
        exit 1
    }
}

function Invoke-Tso([string]$command) {
    Require-Password
    Write-Output (Invoke-TsoCommand $command)
}

function Invoke-Submit([string]$deck) {
    if (-not (Test-Path $deck)) { Emit-Error ("cannot read {0}" -f $deck) 2 }
    try { Submit-Deck (Resolve-Path $deck) } catch { Emit-Error ("card reader failed: {0}" -f $_.Exception.Message) 4 }
}

function Invoke-Console([string]$command) {
    if (-not (Test-HttpConsole)) {
        Emit-Error ("the Hercules HTTP console ({0}:{1}) is not reachable - console commands need it" -f $script:S.Host, $script:S.Http) 2
    }
    $lines = Invoke-HttpConsole $command
    if ($lines) { $lines | ForEach-Object { Write-Output $_ } }
}

function Invoke-LogCommand([int]$count) {
    $file = if (Test-Path $script:S.LogPrev) { $script:S.LogPrev } else { $script:S.LogFile }
    if (Test-Path $file) { Get-Content -Path $file -Encoding UTF8 } else { Write-Output "(no log yet: $file)" }
    Write-Output ''
    Write-Output ("--- host console (last {0}) ---" -f $count)
    (Get-ConsoleTail $count) | ForEach-Object { Write-Output $_ }
}

# ------------------------------------------------------------------ config file
function Read-ConfigFile([string]$path) {
    if (-not (Test-Path $path)) { Emit-Error ("cannot read config {0}" -f $path) 2 }
    foreach ($raw in Get-Content -Path $path -Encoding UTF8) {
        $line = ($raw -replace '#.*$', '').Trim()
        if ($line -eq '' -or -not $line.Contains('=')) { continue }
        $idx = $line.IndexOf('=')
        $key = $line.Substring(0, $idx).Trim().ToLowerInvariant()
        $val = $line.Substring($idx + 1).Trim().Trim('"').Trim("'")
        switch ($key) {
            'host'        { $script:S.Host = $val }
            'port'        { $script:S.Port = [int]$val }
            'http'        { $script:S.Http = [int]$val }
            'http_check'  { $script:S.HttpCheck = $val }
            'user'        { $script:S.User = $val }
            'pass'        { $script:S.Pass = $val }
            'pass_env'    { $script:S.Pass = [Environment]::GetEnvironmentVariable($val) }
            'pass_cmd'    { $script:S.Pass = (& ([ScriptBlock]::Create($val)) 2>$null | Select-Object -First 1) }
            'model'       { $script:S.Model = [int]$val }
            'emulator'    { $script:S.Emulator = $val }
            'mode'        { if ($val -eq 'attach') { $script:S.Attach = [int]$script:S.Attach } }
            'attach_port' { $script:S.Attach = [int]$val }
        }
    }
}

# ------------------------------------------------------------------ dispatch
$Cmd = ''
$CmdArgs = New-Object System.Collections.ArrayList
$argv = $args
$i = 0
# An if/elseif chain: `switch -Regex` runs *every* matching clause, so an option that
# matched '^--json$' also matched the catch-all '^-' and was reported as unknown.
while ($i -lt $argv.Count) {
    $a = [string]$argv[$i]
    if ($a -eq '-h' -or $a -eq '--help') { Show-Usage; exit 0 }
    elseif ($a -eq '--json') { $script:Json = $true }
    elseif ($a -eq '--verbose') { $script:S.Verbose = $true }
    elseif ($a -eq '--quiet') { $script:S.Quiet = $true }
    elseif ($a -eq '--two-phase') { $script:TwoPhase = $true }
    elseif ($a -eq '--force') { $script:Force = $true }
    elseif ($a -eq '--user') { $i++; $script:S.User = [string]$argv[$i] }
    elseif ($a -eq '--pass') { $i++; $script:S.Pass = [string]$argv[$i] }
    elseif ($a -eq '--host') { $i++; $script:S.Host = [string]$argv[$i] }
    elseif ($a -eq '--port') { $i++; $script:S.Port = [int]$argv[$i] }
    elseif ($a -eq '--http') { $i++; $script:S.Http = [int]$argv[$i] }
    elseif ($a -eq '--model') { $i++; $script:S.Model = [int]$argv[$i] }
    elseif ($a -eq '--attach') { $i++; $script:S.Attach = [int]$argv[$i] }
    elseif ($a -eq '--config') { $i++; $script:ConfigFile = [string]$argv[$i] }
    elseif ($a -eq '--emulator') { $i++; $script:S.Emulator = [string]$argv[$i] }
    elseif ($a -eq '--expect-hash') { $i++; $script:ExpectHash = [string]$argv[$i] }
    elseif ($a.StartsWith('-')) { Emit-Error ("unknown option {0}" -f $a) 2 }
    else {
        if ($Cmd -eq '') { $Cmd = $a } else { [void]$CmdArgs.Add($a) }
    }
    $i++
}

Initialize-LogFile ($args -join ' ')
if ($script:ConfigFile) { Read-ConfigFile $script:ConfigFile }

try {
    switch ($Cmd) {
        'health'  { Invoke-Health }
        'list'    { if ($CmdArgs.Count -ge 1) { Invoke-List $CmdArgs[0] } else { Invoke-List '' } }
        'members' { if ($CmdArgs.Count -lt 1) { Emit-Error 'members needs a dataset' 2 }; Invoke-Members $CmdArgs[0] }
        'info'    { if ($CmdArgs.Count -lt 1) { Emit-Error 'info needs a dataset' 2 }; Invoke-Info $CmdArgs[0] }
        'read'    { if ($CmdArgs.Count -lt 1) { Emit-Error 'read needs a member' 2 }
                    $out = if ($CmdArgs.Count -ge 2) { $CmdArgs[1] } else { '-' }
                    Invoke-Read $CmdArgs[0] $out }
        'write'   { if ($CmdArgs.Count -lt 2) { Emit-Error 'write needs a member and a file' 2 }
                    Invoke-Write $CmdArgs[0] $CmdArgs[1] $script:TwoPhase $script:ExpectHash $script:Force }
        'hash'    { if ($CmdArgs.Count -lt 1) { Emit-Error 'hash needs a member' 2 }; Invoke-Hash $CmdArgs[0] }
        'delete'  { if ($CmdArgs.Count -lt 1) { Emit-Error 'delete needs a member' 2 }; Invoke-Delete $CmdArgs[0] }
        'tso'     { if ($CmdArgs.Count -lt 1) { Emit-Error 'tso needs a command' 2 }; Invoke-Tso $CmdArgs[0] }
        'submit'  { if ($CmdArgs.Count -lt 1) { Emit-Error 'submit needs a file' 2 }; Invoke-Submit $CmdArgs[0] }
        'console' { if ($CmdArgs.Count -lt 1) { Emit-Error 'console needs a command' 2 }; Invoke-Console $CmdArgs[0] }
        'log'     { $n = if ($CmdArgs.Count -ge 1) { [int]$CmdArgs[0] } else { 40 }; Invoke-LogCommand $n }
        ''        { Show-Usage; exit 2 }
        default   { Emit-Error ("unknown command: {0}" -f $Cmd) 2 }
    }
} catch {
    $code = 1
    $msg = $_.Exception.Message
    if ($msg -match 'not found in PATH|did not open its script port|no route|refused') { $code = 4 }
    elseif ($msg -match 'authentication|IN USE|TOO MANY|LOGON REJECTED') { $code = 3 }
    elseif ($msg -match 'transfer') { $code = 5 }
    Emit-Error $msg $code
} finally {
    try { Stop-Logon } catch { }
    try { Stop-Session } catch { }
}
