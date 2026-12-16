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

# Project mirror (export/status/sync/put/while/forget). Separate file so the Windows side
# mirrors the bash layout: lib/session.sh + lib/mirror.sh.
$mirrorLib = Join-Path (Join-Path $root 'lib') 'mvs3270-mirror.ps1'
if (-not (Test-Path -LiteralPath $mirrorLib)) {
    [Console]::Error.WriteLine(("mvs.ps1: cannot find the mirror library at {0}" -f $mirrorLib))
    [Console]::Error.WriteLine("  the checkout looks incomplete - run 'git pull --tags'")
    exit 2
}
. $mirrorLib

$importLib = Join-Path (Join-Path $root 'lib') 'mvs3270-import.ps1'
if (-not (Test-Path -LiteralPath $importLib)) {
    [Console]::Error.WriteLine(("mvs.ps1: cannot find the import library at {0}" -f $importLib))
    [Console]::Error.WriteLine("  the checkout looks incomplete - run 'git pull --tags'")
    exit 2
}
. $importLib

# Host-side dataset backups (IEBCOPY/IEBGENER). Same split as bash: lib/backup.sh.
$backupLib = Join-Path (Join-Path $root 'lib') 'mvs3270-backup.ps1'
if (-not (Test-Path -LiteralPath $backupLib)) {
    [Console]::Error.WriteLine(("mvs.ps1: cannot find the backup library at {0}" -f $backupLib))
    [Console]::Error.WriteLine("  the checkout looks incomplete - run 'git pull --tags'")
    exit 2
}
. $backupLib

# Healthcheck (prove the setup works). Same split as bash: lib/healthcheck.sh.
$hcLib = Join-Path (Join-Path $root 'lib') 'mvs3270-healthcheck.ps1'
if (-not (Test-Path -LiteralPath $hcLib)) {
    [Console]::Error.WriteLine(("mvs.ps1: cannot find the healthcheck library at {0}" -f $hcLib))
    [Console]::Error.WriteLine("  the checkout looks incomplete - run 'git pull --tags'")
    exit 2
}
. $hcLib

$script:Json = ($env:MVS_JSON -eq '1')
$script:TwoPhase = $false
$script:ExpectHash = ''
$script:Force = $false
$script:ConfigFile = ''
$script:ConfigMask = ''
$script:SelectList = ''
$script:ExcludeList = ''
$script:MirrorTo = ''
$script:ListOnly = $false
$script:DryRun = $false
# PowerShell cannot bind $null to a [bool] parameter ("Cannot convert value "" to type
# System.Boolean"), so every flag has to start as a real boolean.
$script:StageCheck = $false
$script:StageGo = $false
$script:BackupPlan = $false
$script:BackupSave = $false
$script:BackupFrom = ''
$script:RestoreName = ''
$script:Replace = $false
$script:HcFullFlag = $false
$script:HcKeepFlag = $false
$script:BackupList = ''
$script:BackupSuffix = ''
$script:KeepLocal = $false
$script:NoIgnore = $false
$script:RemoteCheck = $false
$script:AllocLike = ''
$script:AllocOpts = @{}

function Show-Usage {
    @'
usage: mvs.ps1 [options] <command> [args]

commands:
  health                  check host/emulator/logon, print a one-line status
  healthcheck [--full] [--keep]
                          prove the setup: config, session, TSO, transfers, mirror, backups
                          (--full adds VSAM, restore, conflict guard). Creates and deletes
                          scratch datasets under <USER>.MVSCHK; --keep leaves them. exit 7 on
                          any failed check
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

project mirror (see docs/MIRROR.md):
  export [mask]           mirror matching datasets into the project folder
                            --select A,B/C  --exclude A,B/C  --to DIR  --force  --list
  status                  local vs manifest: clean / modified / missing / new
  sync                    push every changed file back (one session)
                            --select/--exclude  --force  --remote  --dry-run
  put <path>              upload one mirror file  [--force] [--dry-run]
  which <path>            which MVS name does this mirror file belong to?
  forget <id|path>...     drop from the mirror, remember it  [--keep-local] [--no-ignore]
  backup <ds>[@target]... host-side copy of whole datasets (IEBCOPY/IEBGENER): the data
                          never leaves MVS, nothing is overwritten. options --suffix, --list=DS
  stage                   the plan for the mirror folder: every local file, its
                          target dataset/member, whether the dataset exists or would be created
                            --check            add what only the host knows (exists? real DCB)
                            --go               do it: create the datasets and upload
                            --select/--exclude, --to DIR, --dry-run, --force
  recover                 stop and restart TSO/TCAS: clears a userid stuck "IN USE"
  alloc <ds>              catalog a new PDS with a TSO ALLOCATE (put/sync need it)
                            --like DS   copy RECFM/LRECL/BLKSIZE from DS
                            --recfm/--lrecl/--blksize/--dir/--space/--unit  --dry-run

options:
  --json                  JSON output
  --user/--pass           TSO credentials
  --host/--port/--http    connection
  --model N               3270 model (default 4)
  --select LIST      export/sync: only these datasets or DS/MEMBER ids
  --exclude LIST     export/sync: leave these out
  --to DIR           mirror root (default: MVS_MIRROR or .mvs3270 mirror_root or mvs)
  --list             export: describe what the mask matches, transfer nothing
  --dry-run          sync/put/stage --go/backup/forget: report, change nothing
  --suffix PATTERN   backup: target suffix, default D%y%m%d (strftime), <=8 chars
  --list=DS          backup: list the backups found on the host for DS
  --check            stage: ask the host whether the target datasets exist
  --go               stage: create the datasets and upload
  --keep-local       forget: leave the files on disk
  --no-ignore        forget: do not remember the decision
  --remote           sync: also compare hashes with the host
  --attach PORT           drive an existing emulator script port (one TSO session per userid)
  --config FILE           read key = value settings (.mvs3270)
  --emulator NAME         s3270 (default) or wc3270 / full path
  --verbose / --quiet
exit: 0 ok | 1 error | 2 usage | 3 auth/in-use | 4 host unreachable | 5 transfer failed | 6 conflict
'@ | Write-Output
}

# ------------------------------------------------------------------ helpers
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
    $base = Get-MaskLiteralBase $mask
    if (-not $base) { Emit-Error 'list: the mask must start with a literal qualifier (e.g. HERC01.*.JCL)' 2 }

    Start-Logon
    $names = @()
    if ($mask -match '[*%?]') {
        $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $base)
        $re = Convert-MaskToRegex $mask
        foreach ($n in (Get-DatasetNames $out)) { if ($n -match $re) { $names += $n } }
    } else {
        # an exact name is asked for directly; "LISTC LEVEL" never returns the level itself
        $out = ''
        try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $mask) } catch { $out = '' }
        if ($out -match '--RECFM' -and $out -notmatch 'NOT FOUND|NOT CATALOGED') {
            $names = @($mask)
        } else {
            $out = Invoke-TsoCommand ("LISTC LEVEL('{0}')" -f $base)
            $names = @(Get-DatasetNames $out)
        }
    }

    if ($script:Json) {
        if ($names.Count -eq 0) { Write-Output '[]'; return }
        $items = @()
        foreach ($n in $names) { $items += ('{{"kind":"NONVSAM","name":"{0}"}}' -f (ConvertTo-JsonEscape $n)) }
        Write-Output ('[' + ($items -join ',') + ']')
    } else {
        if ($names.Count -gt 0) { foreach ($n in $names) { Write-Output $n } }
        else { Write-Output ("(no datasets match {0})" -f $mask) }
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
    try {
        $result = Send-FileGuarded $spec $file $expectHash $force $twoPhase
    } catch {
        $code = 1
        if ($_.Exception.Data.Contains('mvsCode')) { $code = [int]$_.Exception.Data['mvsCode'] }
        Emit-Error $_.Exception.Message $code
    }
    if ($script:Json) {
        Write-Output (ConvertTo-JsonCompact ([ordered]@{ written = $spec; from = $file
            bytes = (Get-Item $file).Length; sha256 = $result.Sha; mode = $result.Mode }))
    } else {
        Write-Output ("wrote {0} ({1} bytes, {2})" -f $spec, (Get-Item $file).Length, $result.Mode)
    }
}

function Invoke-Alloc([string]$ds, [string]$like, [hashtable]$opts, [bool]$dryRun) {
    $recfm = 'FB'; $lrecl = '80'; $blksize = '800'; $dir = '10'; $space = '1,1'
    if ($opts.ContainsKey('recfm')) { $recfm = $opts['recfm'] }
    if ($opts.ContainsKey('lrecl')) { $lrecl = $opts['lrecl'] }
    if ($opts.ContainsKey('blksize')) { $blksize = $opts['blksize'] }
    if ($opts.ContainsKey('dir')) { $dir = $opts['dir'] }
    if ($opts.ContainsKey('space')) { $space = $opts['space'] }

    $sequential = [bool]$opts.ContainsKey('ps')
    $name = $ds.ToUpperInvariant()

    if ($like) {
        Require-Password
        Start-Logon
        $details = Invoke-TsoCommand ("LISTDS '{0}'" -f $like.ToUpperInvariant())
        $attrs = Get-ListdsAttrs $details
        if ($attrs.Recfm) { $recfm = $attrs.Recfm }
        if ($attrs.Lrecl) { $lrecl = $attrs.Lrecl }
        if ($attrs.Blksize) { $blksize = $attrs.Blksize }
    }

    if ($dryRun) {
        if ($sequential) {
            Write-Output ("ALLOCATE DATASET('{0}') NEW CATALOG SPACE({1}) TRACKS DSORG(PS) RECFM({2}) LRECL({3}) BLKSIZE({4})" -f $name, $space, $recfm, $lrecl, $blksize)
        } else {
            Write-Output ("ALLOCATE DATASET('{0}') NEW CATALOG SPACE({1}) TRACKS DIR({2}) RECFM({3}) LRECL({4}) BLKSIZE({5})" -f $name, $space, $dir, $recfm, $lrecl, $blksize)
        }
        return
    }

    Require-Password
    if (-not (New-MvsDataset $name $recfm $lrecl $blksize $space $dir $sequential)) {
        Emit-Error ("alloc {0} failed: {1}" -f $name, $script:S.LastError) 1
    }
    if ($script:Json) { Write-Output (ConvertTo-JsonCompact ([ordered]@{ allocated = $name })) }
    else { Write-Output ("allocated {0}" -f $name) }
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
            'host'        {
                if ($val -match '^([^=]+)=(.+)$') { $script:S.Host = $Matches[1]; if (-not $script:S.TlsName) { $script:S.TlsName = $Matches[2] } }
                else { $script:S.Host = $val }
            }
            'tls_name'    { $script:S.TlsName = $val }
            'port'        { $script:S.Port = [int]$val }
            'http'        { $script:S.Http = [int]$val }
            'http_check'  { $script:S.HttpCheck = $val }
            'user'        { $script:S.User = $val }
            'pass'        { $script:S.Pass = $val }
            'pass_env'    { $script:S.Pass = [Environment]::GetEnvironmentVariable($val) }
            'pass_cmd'    { $script:S.Pass = (& ([ScriptBlock]::Create($val)) 2>$null | Select-Object -First 1) }
            'model'       { $script:S.Model = [int]$val }
            'emulator'    { $script:S.Emulator = $val }
            'mode'        { if ($val -eq 'attach' -and $script:S.Attach -eq 0) { $script:S.Attach = -1 } }
            '__after'     { }
            'attach_port' { $script:S.Attach = [int]$val }
            'mask'        { $script:ConfigMask = $val }
            'mirror_root' { $env:MVS_MIRROR = $val }
            'mirror_autosave'      { }
            'mirror_check_remote'  { }
            'logon_route' { $script:S.LogonRoute = $val }
            'login_script'  { $script:S.LoginScript = $val }
            'login_profile' { $script:S.LoginProfile = $val }
            'applid'        { $script:S.Applid = $val }
            'login_timeout' { $script:S.LoginTimeout = [int]$val }
            'ready_pattern' { $script:S.ReadyPattern = $val }
            'logon_enter_limit' { $script:S.EnterLimit = [int]$val }
        }
    }
    if ($script:S.LoginScript -and -not [IO.Path]::IsPathRooted($script:S.LoginScript)) {
        $script:S.LoginScript = [IO.Path]::Combine((Split-Path $path -Parent), $script:S.LoginScript)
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
    elseif ($a -eq '--select') { $i++; $script:SelectList = [string]$argv[$i] }
    elseif ($a -eq '--exclude') { $i++; $script:ExcludeList = [string]$argv[$i] }
    elseif ($a -eq '--to') { $i++; $script:MirrorTo = [string]$argv[$i] }
    elseif ($a -eq '--list') { $script:ListOnly = $true }
    elseif ($a -like '--list=*') { $script:BackupList = $a.Substring(7) }
    elseif ($a -eq '--suffix') { $i++; $script:BackupSuffix = [string]$argv[$i] }
    elseif ($a -like '--suffix=*') { $script:BackupSuffix = $a.Substring(9) }
    elseif ($a -eq '--dry-run') { $script:DryRun = $true }
    elseif ($a -eq '--check') { $script:StageCheck = $true }
    elseif ($a -eq '--go') { $script:StageGo = $true }
    elseif ($a -eq '--plan') { $script:BackupPlan = $true }
    elseif ($a -eq '--from') { $i++; $script:BackupFrom = [string]$argv[$i] }
    elseif ($a -like '--from=*') { $script:BackupFrom = $a.Substring(7) }
    elseif ($a -eq '--name') { $i++; $script:RestoreName = [string]$argv[$i] }
    elseif ($a -like '--name=*') { $script:RestoreName = $a.Substring(7) }
    elseif ($a -eq '--replace') { $script:Replace = $true }
    elseif ($a -eq '--full' -or $a -eq '--verbose' -or $a -eq '-v') { $script:HcFullFlag = $true }
    elseif ($a -eq '--keep') { $script:HcKeepFlag = $true }
    elseif ($a -eq '--save') { $script:BackupSave = $true }
    elseif ($a -eq '--include') { $i++; $env:MVS_BACKUP_INCLUDE = [string]$argv[$i] }
    elseif ($a -like '--include=*') { $env:MVS_BACKUP_INCLUDE = $a.Substring(10) }
    elseif ($a -eq '--keep-local') { $script:KeepLocal = $true }
    elseif ($a -eq '--no-ignore') { $script:NoIgnore = $true }
    elseif ($a -eq '--remote') { $script:RemoteCheck = $true }
    elseif ($a -eq '--like') { $i++; $script:AllocLike = [string]$argv[$i] }
    elseif ($a -eq '--recfm') { $i++; $script:AllocOpts['recfm'] = [string]$argv[$i] }
    elseif ($a -eq '--lrecl') { $i++; $script:AllocOpts['lrecl'] = [string]$argv[$i] }
    elseif ($a -eq '--blksize') { $i++; $script:AllocOpts['blksize'] = [string]$argv[$i] }
    elseif ($a -eq '--dir') { $i++; $script:AllocOpts['dir'] = [string]$argv[$i] }
    elseif ($a -eq '--space') { $i++; $script:AllocOpts['space'] = [string]$argv[$i] }
    elseif ($a -eq '--unit') { $i++; $script:AllocOpts['unit'] = [string]$argv[$i] }
    elseif ($a.StartsWith('-')) { Emit-Error ("unknown option {0}" -f $a) 2 }
    else {
        if ($Cmd -eq '') { $Cmd = $a } else { [void]$CmdArgs.Add($a) }
    }
    $i++
}

Initialize-LogFile ($args -join ' ')
if (-not $script:ConfigFile) {
    $discovered = Find-ProjectFile
    if ($discovered) {
        $script:ConfigFile = $discovered
        Add-Log ("config: {0} (discovered)" -f $discovered)
    }
}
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
        'export'  { $mask = ''
                    if ($CmdArgs.Count -ge 1) { $mask = $CmdArgs[0] }
                    Invoke-Export $mask $script:SelectList $script:ExcludeList $script:MirrorTo $script:Force $script:ListOnly }
        'status'  { Invoke-MirrorStatus $script:RemoteCheck $script:MirrorTo }
        'sync'    { Invoke-MirrorSync $script:SelectList $script:ExcludeList $script:Force $script:DryRun }
        'put'     { if ($CmdArgs.Count -lt 1) { Emit-Error 'put needs a file' 2 }
                    Invoke-MirrorPut $CmdArgs[0] $script:Force $script:DryRun }
        'which'   { if ($CmdArgs.Count -lt 1) { Emit-Error 'which needs a file' 2 }
                    Invoke-Which $CmdArgs[0] $script:MirrorTo }
        'forget'  { if ($CmdArgs.Count -lt 1) { Emit-Error 'forget needs an id or a path' 2 }
                    $ignore = $true; if ($script:NoIgnore) { $ignore = $false }
                    Invoke-MirrorForget $CmdArgs.ToArray() $script:KeepLocal $ignore $script:DryRun $script:MirrorTo }
        'recover' { Require-Password; Invoke-Recover }
        'restore' {
            Invoke-Restore ([string]$script:CmdArgs[0]) $script:BackupFrom $script:RestoreName `
                ([bool]$script:Replace) ([bool]$script:DryRun) $script:MirrorTo
        }
        'healthcheck' {
            Invoke-Healthcheck ([bool]$script:HcFullFlag) ([bool]$script:HcKeepFlag)
        }
        'backup'  {
            Invoke-Backup ([string[]]$script:CmdArgs) $script:BackupSuffix $script:MirrorTo $script:DryRun $script:BackupList $script:BackupPlan $script:StageCheck $script:BackupSave
        }
        'stage'   {
            if ($script:StageGo) {
                Invoke-Upload $script:SelectList $script:ExcludeList $script:MirrorTo $script:DryRun $script:Force
            } else {
                Invoke-Stage $script:SelectList $script:ExcludeList $script:MirrorTo ([bool]$script:StageCheck)
            }
        }
        'alloc'   { if ($CmdArgs.Count -lt 1) { Emit-Error 'alloc needs a dataset name' 2 }
                    Invoke-Alloc $CmdArgs[0] $script:AllocLike $script:AllocOpts $script:DryRun }
        ''        { Show-Usage; exit 2 }
        default   { Emit-Error ("unknown command: {0}" -f $Cmd) 2 }
    }
} catch {
    $code = 1
    $msg = $_.Exception.Message
    if ($_.Exception.Data.Contains('mvsCode')) { $code = [int]$_.Exception.Data['mvsCode'] }
    elseif ($msg -match 'not found in PATH|did not open its script port|no route|refused') { $code = 4 }
    elseif ($msg -match 'authentication|IN USE|TOO MANY|LOGON REJECTED') { $code = 3 }
    elseif ($msg -match 'transfer|refusing') { $code = 5 }
    Emit-Error $msg $code
} finally {
    try { Stop-Logon } catch { }
    try { Stop-Session } catch { }
}
