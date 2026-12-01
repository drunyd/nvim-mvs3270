# mvs3270 session primitives - PowerShell implementation (Windows).
#
# Mirrors lib/session.sh step by step; the rules are the same because they were learned
# from the same host behaviour (see m0/NOTES.md and docs/CLI.md):
#   1. the session is always logged off, or the userid is stranded
#   2. READY is forced with Clear + Enter (Clear alone leaves no input field)
#   3. Transfer() option names are case-sensitive; option=value with parentheses must be
#      quoted as a whole: "HostFile='DS(MEM)'"
#   4. paged listings end with "***" and no READY; each Enter delivers one page
#   5. Attn (PA1) before LOGOFF aborts a pending IND$FILE
#
# Everything is written for Windows PowerShell 5.1 (no ternary, no ?? operators).

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------------ state
$script:S = @{
    Host       = if ($env:MVS_HOST) { $env:MVS_HOST } else { '192.168.1.142' }
    Port       = if ($env:MVS_PORT) { [int]$env:MVS_PORT } else { 3270 }
    Http       = if ($env:MVS_HTTP) { [int]$env:MVS_HTTP } else { 8038 }
    User       = if ($env:MVS_USER) { $env:MVS_USER } else { 'HERC01' }
    Pass       = if ($env:MVS_PASS) { $env:MVS_PASS } else { '' }
    Model      = if ($env:MVS_MODEL) { [int]$env:MVS_MODEL } else { 4 }
    Emulator   = if ($env:MVS_EMULATOR) { $env:MVS_EMULATOR } else { 's3270' }
    Attach     = if ($env:MVS_ATTACH) { [int]$env:MVS_ATTACH } else { 0 }
    LogLines   = if ($env:MVS_LOG_LINES) { [int]$env:MVS_LOG_LINES } else { 400 }
    Verbose    = ($env:MVS_VERBOSE -eq '1')
    Quiet      = ($env:MVS_QUIET -eq '1')
    CacheDir   = if ($env:MVS_CACHE) { $env:MVS_CACHE }
                 elseif ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'mvs3270' }
                 else { Join-Path $env:TEMP 'mvs3270' }
    Tcp        = $null
    Stream     = $null
    Reader     = $null
    Writer     = $null
    Proc       = $null
    ScriptPort = 0
    Started    = $false
    Attached   = $false
    LoggedOn   = $false
    HttpCheck  = if ($env:MVS_HTTP_CHECK) { $env:MVS_HTTP_CHECK } else { 'auto' }
    HttpState  = ''            # cached probe: 'up' | 'down'
    LoginTime  = ''
    LastError  = ''
    OutFile    = ''
}
if (-not (Test-Path $script:S.CacheDir)) { New-Item -ItemType Directory -Path $script:S.CacheDir -Force | Out-Null }
$script:S.LogFile = Join-Path $script:S.CacheDir 'last.log'
$script:S.LogPrev = Join-Path $script:S.CacheDir 'last.log.prev'

function Write-Verbose2($msg) { if ($script:S.Verbose) { [Console]::Error.WriteLine("[mvs] $msg") } }
function Write-Info($msg)     { if (-not $script:S.Quiet) { [Console]::Error.WriteLine($msg) } }

function Write-StdoutRaw([string]$text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $out = [Console]::OpenStandardOutput()
    $out.Write($bytes, 0, $bytes.Length)
    $out.Flush()
}

# ------------------------------------------------------------------ diagnostics
function Initialize-LogFile([string]$argv) {
    if (Test-Path $script:S.LogFile) { Copy-Item -Force $script:S.LogFile $script:S.LogPrev }
    $lines = @(
        ('=== mvs3270 {0} ===' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')),
        ('host   : {0}:{1} (http {2})' -f $script:S.Host, $script:S.Port, $script:S.Http),
        ('user   : {0}' -f $script:S.User),
        ('command: {0}' -f $argv),
        ''
    )
    Set-Content -Path $script:S.LogFile -Value $lines -Encoding UTF8
}

function Add-Log([string]$msg) {
    Add-Content -Path $script:S.LogFile -Value $msg -Encoding UTF8
}

function Add-ScreenSnapshot {
    if (-not $script:S.Started) { return }
    try {
        $screen = Get-Screen
        Add-Log '--- screen ---'
        foreach ($l in ($screen -split "`n")) {
            if ($l.Trim().Length -gt 0) { Add-Log $l.TrimEnd() }
        }
    } catch { }
}

function Add-HostMessages([int]$count) {
    try {
        Add-Log '--- host console ---'
        $text = (Invoke-HttpConsole ('/d a,l') ) | Out-String
        foreach ($l in (Get-ConsoleTail $count)) { Add-Log $l }
    } catch { }
}

function Write-Diag([string]$msg) {
    Add-Log ("ERROR: {0}" -f $msg)
    if ($script:S.LastError) { Add-Log ("emulator: {0}" -f $script:S.LastError) }
    Add-ScreenSnapshot
    Add-HostMessages 25
}

# ------------------------------------------------------------------ script port protocol
function Open-ScriptPort([int]$port) {
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect('127.0.0.1', $port)
    $client.ReceiveTimeout = 60000
    $script:S.Tcp = $client
    $script:S.Stream = $client.GetStream()
    $script:S.Stream.ReadTimeout = 60000
    $script:S.Writer = New-Object System.IO.StreamWriter($script:S.Stream)
    $script:S.Writer.NewLine = "`n"
    $script:S.Writer.AutoFlush = $true
    $script:S.Reader = New-Object System.IO.StreamReader($script:S.Stream)
}

function Close-ScriptPort {
    foreach ($o in @($script:S.Writer, $script:S.Reader, $script:S.Stream, $script:S.Tcp)) {
        if ($null -ne $o) { try { $o.Dispose() } catch { } }
    }
    $script:S.Writer = $null; $script:S.Reader = $null; $script:S.Stream = $null; $script:S.Tcp = $null
}

# Sends one action and consumes its reply: 0..n "data: ..." lines, then ok/error,
# then the emulator's status line.
function Invoke-Action([string]$action) {
    $script:S.LastError = ''
    if ($null -eq $script:S.Writer) { throw 'script port is not connected' }
    $script:S.Writer.WriteLine($action)
    $data = New-Object System.Collections.ArrayList
    while ($true) {
        $line = $script:S.Reader.ReadLine()
        if ($null -eq $line) { $script:S.LastError = 'connection closed'; throw 'script port closed' }
        if ($line -eq 'ok') { break }
        if ($line.StartsWith('error')) { $script:S.LastError = $line; break }
        if ($line.StartsWith('data: ')) { [void]$data.Add($line.Substring(6)) }
    }
    # consume the status line ("U F P C(host) I 4 24 80 ...")
    try {
        if ($script:S.Stream.DataAvailable -or $true) { $null = $script:S.Reader.ReadLine() }
    } catch { }
    return ,@($data.ToArray())
}

function Get-Screen { return ((Invoke-Action 'ascii') -join "`n") }

function Wait-Pattern([string]$pattern, [int]$timeoutMs = 20000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        if ((Get-Screen) -match $pattern) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

function Wait-Change([string]$before, [int]$timeoutMs = 8000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        if ((Get-Screen) -ne $before) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

# ------------------------------------------------------------------ emulator lifecycle
function Start-EmulatorProcess {
    $exe = $script:S.Emulator
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) {
        throw ("{0} not found in PATH - install suite3270 for Windows (s3270.exe)" -f $exe)
    }
    $port = 0
    if ($env:MVS_SP) { $port = [int]$env:MVS_SP }
    else { $port = Get-Random -Minimum 4100 -Maximum 4800 }
    $script:S.ScriptPort = $port
    $args = @('-scriptport', "$port", '-model', "$($script:S.Model)", $script:S.Host, "$($script:S.Port)")
    $script:S.Proc = Start-Process -FilePath $exe -ArgumentList $args -PassThru -WindowStyle Hidden
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        try { Open-ScriptPort $port; return } catch { Start-Sleep -Milliseconds 100 }
    }
    throw ("emulator did not open its script port {0}" -f $port)
}

function Connect-ExistingSession {
    Open-ScriptPort $script:S.Attach
    $script:S.ScriptPort = $script:S.Attach
    $script:S.Attached = $true
}

function Start-Session {
    if ($script:S.Started) { return }
    if ($script:S.Attach -gt 0) {
        Connect-ExistingSession
    } else {
        Start-EmulatorProcess
    }
    $script:S.Started = $true
}

function Stop-Session {
    if (-not $script:S.Started) { return }
    if ($script:S.Attached) {
        Close-ScriptPort                # never quit somebody else's emulator
    } else {
        try { [void](Invoke-Action 'Quit') } catch { }
        Close-ScriptPort
        if ($script:S.Proc) {
            Start-Sleep -Milliseconds 200
            try { if (-not $script:S.Proc.HasExited) { $script:S.Proc.Kill() } } catch { }
        }
    }
    $script:S.Started = $false
    $script:S.LoggedOn = $false
}

# ------------------------------------------------------------------ logon / logoff
function Test-LogonFatal {
    $screen = Get-Screen
    if ($screen -match 'PASSWORD NOT AUTHORIZED|NOT AUTHORIZED TO USE TSO') {
        $script:S.LastError = ("authentication failed for {0} (password rejected)" -f $script:S.User); return 3
    }
    if ($screen -match 'IN USE|IKJ606I') {
        $script:S.LastError = ("userid {0} already has a TSO session (logged on elsewhere?) - use attach mode, or clear it with 'P TSO' + 'S TSO'" -f $script:S.User); return 3
    }
    if ($screen -match 'TOO MANY ATTEMPTS|IKJ605I') {
        $script:S.LastError = ("too many logon attempts - TSO terminated logon processing for {0}" -f $script:S.User); return 3
    }
    if ($screen -match 'LOGON REJECTED|IKJ56425I') {
        $script:S.LastError = ("logon rejected for {0}" -f $script:S.User); return 3
    }
    if ($screen -match 'ENTER LOGON OR LOGOFF') {
        $script:S.LastError = 'TSO dropped back to the logon prompt - logon failed'; return 3
    }
    if ($screen -match 'INPUT NOT RECOGNIZED') {
        $script:S.LastError = 'terminal is not accepting logon input (INPUT NOT RECOGNIZED) - a stranded session probably holds the device; clear it with P TSO + S TSO, or IPL'; return 3
    }
    return 0
}

function Enter-Ready {
    [void](Invoke-Action 'Clear')
    Start-Sleep -Milliseconds 120
    [void](Invoke-Action 'Enter')
    [void](Wait-Pattern 'READY' 8000)
}

function Start-Logon {
    if ($script:S.Started -and $script:S.LoggedOn) { return }

    if (-not $script:S.Attached) {
        Start-Session
        [void](Invoke-Action 'Clear')
        [void](Wait-Pattern 'IKJ56700A|Logon|ENTER USERID' 5000)
        $rc = Test-LogonFatal
        if ($rc -ne 0) { throw $script:S.LastError }

        [void](Invoke-Action ('String("{0}")' -f $script:S.User))
        [void](Invoke-Action 'Enter')
        [void](Wait-Pattern 'PASSWORD|TSO Applications|IKJ|Welcome' 8000)
        $rc = Test-LogonFatal
        if ($rc -ne 0) { throw $script:S.LastError }

        if ((Get-Screen) -match 'PASSWORD') {
            [void](Invoke-Action ('String("{0}")' -f $script:S.Pass))
            [void](Invoke-Action 'Enter')
            [void](Wait-Pattern 'TSO Applications|Welcome to the TSO|BROADCAST|NOT AUTHORIZED|IN USE|LOGON REJECTED|TOO MANY|ENTER LOGON' 10000)
            $rc = Test-LogonFatal
            if ($rc -ne 0) { throw $script:S.LastError }
        }

        $prev = ''
        $same = 0
        for ($i = 0; $i -lt 8; $i++) {
            $screen = Get-Screen
            if ($screen -match 'TSO Applications') { break }
            $rc = Test-LogonFatal
            if ($rc -ne 0) { throw $script:S.LastError }
            if ($prev -eq $screen) { $same++ } else { $same = 0 }
            if ($same -ge 2) { throw 'unexpected screen during logon (no progress after 3 Enters)' }
            $prev = $screen
            [void](Invoke-Action 'Enter')
            Start-Sleep -Milliseconds 400
        }
        if (-not ((Get-Screen) -match 'TSO Applications')) {
            throw 'did not reach the TSO Applications menu'
        }
    }

    $script:S.LoginTime = (Get-Date).ToString('HH.mm.ss')
    [void](Invoke-Action 'PF(3)')
    if (-not (Wait-Pattern 'READY' 8000)) {
        [void](Invoke-Action 'PF(3)')
        if (-not (Wait-Pattern 'READY' 8000)) { throw 'did not reach TSO READY' }
    }
    $script:S.LoggedOn = $true
}

function Get-HostLogoffSeen {
    if (-not (Test-HttpConsole)) { return $false }
    $tail = Get-ConsoleTail $script:S.LogLines
    $seen = $false
    foreach ($l in $tail) {
        if ($l -match ('IEF125I\s+' + [regex]::Escape($script:S.User))) { $seen = $false }
        if ($l -match ('IEF126I\s+' + [regex]::Escape($script:S.User))) { $seen = $true }
    }
    return $seen
}

function Stop-Logon {
    if (-not $script:S.Started) { return }
    if ($script:S.Attached) {
        Enter-Ready                        # leave the borrowed session tidy, logged on
        return
    }
    if (-not $script:S.LoggedOn) {
        try { [void](Invoke-Action 'Clear') } catch { }
        return
    }
    $loggedOffPat = 'Logon ===>|CREDITS|ENTER USERID|IKJ56700A|Hercules Version'
    $screenWait = 4000
    if (Test-HttpConsole) { $screenWait = 2000 }
    $ok = $false
    try {
        [void](Invoke-Action 'Attn')
        [void](Invoke-Action 'Clear')
        Start-Sleep -Milliseconds 100
        [void](Invoke-Action ('String("LOGOFF")'))
        [void](Invoke-Action 'Enter')
        Start-Sleep -Milliseconds 300
        if (Get-HostLogoffSeen) { $ok = $true }
        elseif (Wait-Pattern $loggedOffPat $screenWait) { $ok = $true }
        if (-not $ok) {
            [void](Invoke-Action 'Clear')
            Start-Sleep -Milliseconds 100
            [void](Invoke-Action ('String("LOGOFF")'))
            [void](Invoke-Action 'Enter')
            Start-Sleep -Milliseconds 300
            if (Get-HostLogoffSeen) { $ok = $true }
            elseif (Wait-Pattern $loggedOffPat $screenWait) { $ok = $true }
        }
        if (-not $ok) {
            if (Test-HttpConsole) {
                Write-Info ("WARNING: {0} may still be logged on - check for a stranded session" -f $script:S.User)
            } else {
                Write-Info "WARNING: logoff could not be verified (no HTTP console); if the userid is now IN USE, clear TSO with 'P TSO' + 'S TSO'"
            }
        }
    } catch {
        Write-Info ("WARNING: logoff failed: {0}" -f $_.Exception.Message)
    }
    $script:S.LoggedOn = $false
}

# ------------------------------------------------------------------ TSO
function Invoke-TsoCommand([string]$command) {
    Start-Logon
    Enter-Ready
    [void](Invoke-Action ('String("{0}")' -f $command))
    [void](Invoke-Action 'Enter')
    [void](Wait-Pattern '\*\*\*|READY|INVALID|NOT |IKJ' 20000)

    $collected = New-Object System.Collections.ArrayList
    for ($page = 0; $page -lt 60; $page++) {
        $screen = Get-Screen
        $hasMarker = $false
        foreach ($line in ($screen -split "`n")) {
            $l = $line.TrimEnd()
            if ($l -match '^\s*\*\*\*\s*$') { $hasMarker = $true; continue }
            if ($l.Trim().Length -eq 0) { continue }
            if ($l -match '^\s*READY\s*$') { continue }
            if ($l.Contains($command)) { continue }
            [void]$collected.Add($l)
        }
        if (-not $hasMarker) { break }
        [void](Invoke-Action 'Enter')
        [void](Wait-Pattern '\*\*\*|READY' 20000)
    }
    return ($collected.ToArray() -join "`n")
}

# ------------------------------------------------------------------ transfers
function Format-TransferOption([string]$name, [string]$value) {
    if ($value -match '[()\s]') { return ('"{0}={1}"' -f $name, $value) }
    return ('{0}={1}' -f $name, $value)
}

function Transfer-Get([string]$spec, [string]$localFile) {
    Enter-Ready
    if (Test-Path $localFile) { Remove-Item -Force $localFile }
    $arg = Format-TransferOption 'HostFile' ("'{0}'" -f $spec)
    $action = 'Transfer(Direction=receive,{0},LocalFile={1},Mode=ascii,Cr=remove,Exist=replace)' -f $arg, $localFile
    [void](Invoke-Action $action)
    if ($script:S.LastError) { throw ("transfer failed: {0}" -f $script:S.LastError) }
}

function Transfer-Put([string]$spec, [string]$localFile) {
    Enter-Ready
    $arg = Format-TransferOption 'HostFile' ("'{0}'" -f $spec)
    $action = 'Transfer(Direction=send,{0},LocalFile={1},Mode=ascii,Cr=remove,Exist=replace)' -f $arg, $localFile
    [void](Invoke-Action $action)
    if ($script:S.LastError) { throw ("transfer failed: {0}" -f $script:S.LastError) }
}

function Get-RemoteHash([string]$spec) {
    $tmp = [IO.Path]::GetTempFileName()
    try {
        Transfer-Get $spec $tmp
        return Get-LocalHash $tmp
    } finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }
}

function Get-LocalHash([string]$path) {
    return (Get-FileHash -Algorithm SHA256 -Path $path).Hash.ToLowerInvariant()
}

# ------------------------------------------------------------------ console (8038, optional)
# Only used to verify a logoff, to add hints to logon failures and by `console`.
# With a 3270-only connection set MVS_HTTP_CHECK=off (or let the probe fail once).
function Test-HttpConsole {
    if ($script:S.HttpCheck -eq 'off') { return $false }
    if ($script:S.HttpCheck -eq 'on') { return $true }
    if ($script:S.HttpState -eq 'up') { return $true }
    if ($script:S.HttpState -eq 'down') { return $false }
    try {
        $url = 'http://{0}:{1}/' -f $script:S.Host, $script:S.Http
        $null = Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -TimeoutSec 2
        $script:S.HttpState = 'up'; return $true
    } catch {
        $script:S.HttpState = 'down'
        Write-Verbose2 ("http console on {0}:{1} is not reachable - running 3270-only" -f $script:S.Host, $script:S.Http)
        return $false
    }
}

function Get-ConsoleTail([int]$count) {
    if (-not (Test-HttpConsole)) { return @() }
    $url = 'http://{0}:{1}/cgi-bin/tasks/syslog' -f $script:S.Host, $script:S.Http
    $body = 'msgcount={0}&norefresh=1' -f $count
    $resp = Invoke-WebRequest -Uri $url -Method Post -Body $body -UseBasicParsing -TimeoutSec 10
    $text = $resp.Content -replace "`0", ''
    return ($text -split "`n" | Where-Object { $_ -match '(HH[CF]|IEE|IEA|IEF|IEC|IST|IKJ|IKT|IRA|IAT|\$HASP)' -and $_ -notmatch '^HHC00008I' } | Select-Object -Last $count)
}

function Invoke-HttpConsole([string]$command) {
    if (-not (Test-HttpConsole)) { return @() }
    $url = 'http://{0}:{1}/cgi-bin/tasks/syslog' -f $script:S.Host, $script:S.Http
    $body = 'command=' + [Uri]::EscapeDataString($command)
    try {
        $resp = Invoke-WebRequest -Uri $url -Method Post -Body $body -UseBasicParsing -TimeoutSec 15
        return (($resp.Content -replace "`0", '') -split "`n" |
                Where-Object { $_ -match '(HH[CF]|IEE|IEA|IEF|IEC|IST|IKJ|IKT|IRA|IAT|\$HASP)' -and $_ -notmatch '^HHC00008I' })
    } catch { return @() }
}

# ------------------------------------------------------------------ card reader
function Submit-Deck([string]$deckFile) {
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect($script:S.Host, 3505)
    $stream = $client.GetStream()
    $bytes = [IO.File]::ReadAllBytes($deckFile)
    $stream.Write($bytes, 0, $bytes.Length)
    $eof = [Text.Encoding]::ASCII.GetBytes("/*EOF`n")
    $stream.Write($eof, 0, $eof.Length)
    $stream.Flush()
    $stream.Dispose(); $client.Dispose()
    Write-Info ("submitted {0} to {1}:3505" -f (Split-Path $deckFile -Leaf), $script:S.Host)
}
