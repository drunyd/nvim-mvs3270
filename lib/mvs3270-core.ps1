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
# Values are computed first: `Key = if (...) {...}` is not portable across PowerShell
# versions inside a hashtable literal.
$cfgHost   = '192.168.1.142'; if ($env:MVS_HOST)   { $cfgHost = $env:MVS_HOST }
# TLS: "host = <ip>=<name>" or a separate tls_name; port 992 means TLS to x3270
$cfgTlsName = '';             if ($env:MVS_TLS_NAME) { $cfgTlsName = $env:MVS_TLS_NAME }
if ($cfgHost -match '^([^=]+)=(.+)$') {
    $cfgHost = $Matches[1]
    if (-not $cfgTlsName) { $cfgTlsName = $Matches[2] }
}
$cfgPort   = 3270;            if ($env:MVS_PORT)   { $cfgPort = [int]$env:MVS_PORT }
$cfgHttp   = 8038;            if ($env:MVS_HTTP)   { $cfgHttp = [int]$env:MVS_HTTP }
$cfgUser   = 'HERC01';        if ($env:MVS_USER)   { $cfgUser = $env:MVS_USER }
$cfgPass   = '';              if ($env:MVS_PASS)   { $cfgPass = $env:MVS_PASS }
$cfgModel  = 4;               if ($env:MVS_MODEL)  { $cfgModel = [int]$env:MVS_MODEL }
$cfgEmu    = 's3270';         if ($env:MVS_EMULATOR) { $cfgEmu = $env:MVS_EMULATOR }
$cfgAttach = 0;               if ($env:MVS_ATTACH) { $cfgAttach = [int]$env:MVS_ATTACH }
$cfgLogN   = 400;             if ($env:MVS_LOG_LINES) { $cfgLogN = [int]$env:MVS_LOG_LINES }
$cfgCheck  = 'auto';          if ($env:MVS_HTTP_CHECK) { $cfgCheck = $env:MVS_HTTP_CHECK }
$cfgRoute  = '';              if ($env:MVS_LOGON_ROUTE) { $cfgRoute = $env:MVS_LOGON_ROUTE }
$cfgReady  = 'READY';         if ($env:MVS_READY_PATTERN) { $cfgReady = $env:MVS_READY_PATTERN }
$cfgEnterL = 3;               if ($env:MVS_LOGON_ENTER_LIMIT) { $cfgEnterL = [int]$env:MVS_LOGON_ENTER_LIMIT }
$cfgLoginScript = '';         if ($env:MVS_LOGIN_SCRIPT) { $cfgLoginScript = $env:MVS_LOGIN_SCRIPT }
$cfgLoginProfile = '';        if ($env:MVS_LOGIN_PROFILE) { $cfgLoginProfile = $env:MVS_LOGIN_PROFILE }
$cfgApplid = 'TSO';           if ($env:MVS_APPLID) { $cfgApplid = $env:MVS_APPLID }
$cfgLoginTimeout = 10000;     if ($env:MVS_LOGIN_TIMEOUT) { $cfgLoginTimeout = [int]$env:MVS_LOGIN_TIMEOUT }
$cfgLogoffCmd = 'LOGOFF';     if ($env:MVS_LOGOFF_COMMAND) { $cfgLogoffCmd = $env:MVS_LOGOFF_COMMAND }
$cfgLoggedOff = 'Logon ===>|CREDITS|ENTER USERID|IKJ56700A|Hercules Version'
if ($env:MVS_LOGGED_OFF_PATTERN) { $cfgLoggedOff = $env:MVS_LOGGED_OFF_PATTERN }
$cfgCache = $null
if ($env:MVS_CACHE) { $cfgCache = $env:MVS_CACHE }
elseif ($env:LOCALAPPDATA) { $cfgCache = Join-Path $env:LOCALAPPDATA 'mvs3270' }
elseif ($env:TEMP) { $cfgCache = Join-Path $env:TEMP 'mvs3270' }
else { $cfgCache = Join-Path ([IO.Path]::GetTempPath()) 'mvs3270' }

$script:S = @{
    Host       = $cfgHost
    TlsName    = $cfgTlsName
    Port       = $cfgPort
    Http       = $cfgHttp
    User       = $cfgUser
    Pass       = $cfgPass
    Model      = $cfgModel
    Emulator   = $cfgEmu
    Attach     = $cfgAttach
    LogLines   = $cfgLogN
    HttpCheck  = $cfgCheck
    LogonRoute = $cfgRoute
    ReadyPattern = $cfgReady
    EnterLimit = $cfgEnterL
    CredsSent  = $false
    LoginScript = $cfgLoginScript
    LoginProfile = $cfgLoginProfile
    Applid     = $cfgApplid
    LoginTimeout = $cfgLoginTimeout
    LogoffCommand = $cfgLogoffCmd
    LoggedOffPattern = $cfgLoggedOff
    HttpState  = ''
    Verbose    = ($env:MVS_VERBOSE -eq '1')
    Quiet      = ($env:MVS_QUIET -eq '1')
    CacheDir   = $cfgCache
    Proc       = $null
    ScriptPort = 0
    Started    = $false
    Attached   = $false
    LoggedOn   = $false
    LoginTime  = ''
    LastError  = ''
    OutFile    = ''
}
if (-not (Test-Path $script:S.CacheDir)) { New-Item -ItemType Directory -Path $script:S.CacheDir -Force | Out-Null }
$script:S.LogFile = Join-Path $script:S.CacheDir 'last.log'
$script:S.LogPrev = Join-Path $script:S.CacheDir 'last.log.prev'

# Progress events for a client that shows a task log: lines starting with '#' on stderr.
# Everything else on stderr stays a warning/error.
$script:S.Progress = ($env:MVS_PROGRESS -eq '1')
$script:S.CancelFile = $env:MVS_CANCEL_FILE
function Write-Progress2([string]$ev, [string]$text) {
    if (-not $script:S.Progress) { return }
    # one line per event: an emulator message can be multi-line
    $t = ($text -replace "[\r\n]+", ' ' -replace "\s+", ' ').Trim()
    if ($t.Length -gt 200) { $t = $t.Substring(0, 200) }
    [Console]::Error.WriteLine(('#{0} {1}' -f $ev, $t))
    Add-Log ('#{0} {1}' -f $ev, $text)
}
# Cancel: the client drops a file and the CLI stops between two items, never mid-transfer,
# so the session is still logged off and nothing is half written.
# A transfer can take the connection down: the host drops the TLS session mid-transfer
# ("tls: recv: error 10054 ... forcibly closed", "disconnected") and then every later Transfer
# fails with a bare "error" because there is no session any more.
function Test-ConnectionLost([string]$reason) {
    if (-not $reason) { return $false }
    return ($reason -match '(?i)10054|forcibly closed|connection reset|broken pipe|disconnected|not connected|socket')
}

function Restart-Session-Safe {
    Write-Progress2 'note' 'reconnecting after the connection was dropped'
    try {
        Stop-Session
        Start-Session
        if (-not $script:S.Attached) {
            if (Test-LoginHaveScript) { [void](Invoke-LoginScript) }
            else { [void](Start-Logon) }
        }
        return $true
    } catch { return $false }
}

function Test-CancelRequested {
    if (-not $script:S.CancelFile) { return $false }
    return (Test-Path $script:S.CancelFile)
}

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
# One TCP connection per action, exactly like x3270if: s3270 serves a request, writes
# data + ok/error and the client closes. Keeping a socket open desynchronises the
# stream (the second action then finds the port closed).
function Invoke-Action([string]$action) {
    $script:S.LastError = ''
    if (-not $script:S.ScriptPort) { throw 'no script port (session not started)' }
    $client = New-Object System.Net.Sockets.TcpClient
    $stream = $null
    try {
        $client.Connect('127.0.0.1', $script:S.ScriptPort)
        $stream = $client.GetStream()
        # A transfer needs minutes (a large member on a slow link); anything else - ascii,
        # Clear, PF(n), Enter - must fail in seconds, not after five minutes of hanging.
        if ($action -match '^\s*Transfer\(') { $stream.ReadTimeout = 300000 }
        elseif ($action -match '^\s*Wait\(') { $stream.ReadTimeout = 45000 }   # Wait(30,Unlock)
        else { $stream.ReadTimeout = 15000 }
        $bytes = [Text.Encoding]::UTF8.GetBytes($action + "`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $sb = New-Object System.Text.StringBuilder
        $buf = New-Object byte[] 65536
        while ($true) {
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $n))
            $text = $sb.ToString()
            if ($text -match '(?m)^ok\r?$' -or $text -match '(?m)^error') { break }
        }
        $script:S.LastRaw = $sb.ToString()
        $data = @()
        foreach ($l in ($sb.ToString() -split "`r?`n")) {
            if ($l.StartsWith('data: ')) { $data += $l.Substring(6) }
            elseif ($l.StartsWith('error')) { $script:S.LastError = $l }
        }
        return ,$data
    } finally {
        if ($stream) { try { $stream.Dispose() } catch { } }
        try { $client.Dispose() } catch { }
    }
}

function Get-Screen { return ((Invoke-Action 'ascii') -join "`n") }

# case-insensitive: logon panels are often mixed case
function Wait-Pattern([string]$pattern, [int]$timeoutMs = 20000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        if ((Get-Screen) -match $pattern) { return $true }   # -match ignores case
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
function Test-ScriptPort([int]$port) {
    try { $null = Invoke-Action 'ascii'; return $true } catch { return $false }
}

function Start-EmulatorProcess {
    $exe = $script:S.Emulator
    if (-not (Get-Command $exe -ErrorAction SilentlyContinue)) {
        throw ("{0} not found in PATH - install suite3270 for Windows (s3270.exe)" -f $exe)
    }
    $port = 0
    if ($env:MVS_SP) { $port = [int]$env:MVS_SP }
    else { $port = Get-Random -Minimum 4100 -Maximum 4800 }
    $script:S.ScriptPort = $port
    # -port takes the port, and the host is ONE positional so that the x3270 "host=name"
    # form (the TLS name to verify) is not split in two. Port 992 means TLS.
    $hostArg = $script:S.Host
    if ($script:S.TlsName) { $hostArg = ('{0}={1}' -f $script:S.Host, $script:S.TlsName) }
    $argList = @('-scriptport', "$port", '-model', "$($script:S.Model)", '-port', "$($script:S.Port)", $hostArg)
    if ($env:MVS_EMULATOR_TRACE -eq '1') {
        # the IND$FILE exchange, for when a transfer fails and the screen says nothing useful
        $argList += @('-trace', '-tracefile', (Join-Path $script:S.CacheDir ('trace-{0}.log' -f $port)))
        Write-Progress2 'note' ('emulator trace: {0}' -f (Join-Path $script:S.CacheDir ('trace-{0}.log' -f $port)))
    }

    # The emulator runs windowless: keep what it says, or a failure is just "the port did
    # not open" with no reason. Two files, because Start-Process wants separate streams.
    $outLog = Join-Path $script:S.CacheDir ("emulator-{0}.out" -f $port)
    $errLog = Join-Path $script:S.CacheDir ("emulator-{0}.err" -f $port)
    Remove-Item -Force $outLog, $errLog -ErrorAction SilentlyContinue

    # -WindowStyle does not exist outside Windows, so splat it conditionally
    $spArgs = @{ FilePath = $exe; ArgumentList = $argList; PassThru = $true
                 RedirectStandardOutput = $outLog; RedirectStandardError = $errLog }
    if ($env:OS -eq 'Windows_NT') { $spArgs['WindowStyle'] = 'Hidden' }
    Write-Progress2 'session' ('connect {0}:{1}{2}' -f $script:S.Host, $script:S.Port,
        $(if ($script:S.TlsName) { ' (tls ' + $script:S.TlsName + ')' } else { '' }))
    $script:S.Proc = Start-Process @spArgs
    Add-Log ("emulator: {0} {1} (log {2})" -f $exe, ($argList -join ' '), $errLog)

    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        if (Test-ScriptPort $port) { return }
        # the emulator exited: waiting the full 20 s would just hide the reason
        if ($script:S.Proc.HasExited) { break }
        Start-Sleep -Milliseconds 150
    }

    # what did it say?
    $reason = @()
    foreach ($f in @($errLog, $outLog)) {
        if (Test-Path $f) {
            foreach ($line in (Get-Content $f -ErrorAction SilentlyContinue | Where-Object { $_ -match '\S' } | Select-Object -Last 4)) {
                $reason += $line.Trim()
            }
        }
    }
    $detail = ''
    if ($reason.Count -gt 0) { $detail = (': ' + ($reason -join ' | ')) }
    elseif ($script:S.Proc.HasExited) { $detail = (': s3270 exited with code {0}' -f $script:S.Proc.ExitCode) }
    foreach ($line in $reason) { Add-Log ("emulator: {0}" -f $line) }
    throw ("emulator did not open its script port {0} (tried {1}:{2} model {3}){4} - its output is in {5}" -f `
        $port, $hostArg, $script:S.Port, $script:S.Model, $detail, $errLog)
}

function Connect-ExistingSession {
    if ($script:S.Attach -le 0) {
        throw (New-MvsError 'attach mode needs a port: set attach_port in .mvs3270 or pass --attach PORT' 2)
    }
    Write-Progress2 'session' ('attach to script port {0}' -f $script:S.Attach)
    $script:S.ScriptPort = $script:S.Attach
    # Wait up to 8 s (bash waits 80 x 0.1 s) for the script port to answer. An *empty* screen
    # is still an answer: a blank 3270 screen is legal (e.g. after LOGOFF), and "is it
    # running with -scriptport?" would be the wrong thing to say about it - finding READY is
    # Start-Logon's job, with its own message. Never start, log on to, log off, or quit this
    # emulator.
    $deadline = (Get-Date).AddSeconds(8)
    $answered = $false
    while ((Get-Date) -lt $deadline) {
        try {
            $null = Get-Screen
            $answered = $true
            break
        } catch { }
        Start-Sleep -Milliseconds 100
    }
    if (-not $answered) {
        $script:S.ScriptPort = 0
        throw (New-MvsError ("cannot talk to the emulator's script port {0} (is it running with -scriptport?)" -f $script:S.Attach) 4)
    }
    $script:S.Attached = $true
    return
}

function Start-Session {
    if ($script:S.Started) { return }
    if ($script:S.Attach -ne 0) { Connect-ExistingSession } else { Start-EmulatorProcess }
    $script:S.Started = $true
}

function Stop-Session {
    if (-not $script:S.Started) { return }
    if (-not $script:S.Attached) {
        try { [void](Invoke-Action 'Quit') } catch { }
        if ($script:S.Proc) {
            Start-Sleep -Milliseconds 200
            try { if (-not $script:S.Proc.HasExited) { $script:S.Proc.Kill() } } catch { }
        }
    }
    $script:S.ScriptPort = 0
    $script:S.Started = $false
    # an attached session is left logged on (Stop-Logon only returns it to READY): saying
    # "logoff" here would be a lie in the task log
    if (-not $script:S.Attached) { Write-Progress2 'logoff' $script:S.User }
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

function Test-IspfShown {
    return ((Get-Screen) -match 'ISPF primary option menu|ISPF PARMS|PANEL\s*:\s*ISP')
}

# Leave ISPF with PF(3): TK5 logs you straight into the primary option menu, and LOGOFF
# typed there lands in the Option field ("INVALID OPTION SELECTED") - nothing logs off.
function Exit-Ispf([int]$max = 3) {
    for ($i = 0; $i -lt $max; $i++) {
        if (-not (Test-IspfShown)) {
            if ((Get-Screen) -match $script:S.ReadyPattern) { return $true }
            return $false
        }
        Write-Verbose2 'leaving ISPF (PF3)'
        [void](Invoke-Action 'PF(3)')
        [void](Wait-Pattern 'READY|Option|ISPF|LOGON' 6000)
        if ((Get-Screen) -match $script:S.ReadyPattern) { return $true }
    }
    return ((Get-Screen) -match $script:S.ReadyPattern)
}

# One step of the logon route. Returns $false for an unknown token.
function Invoke-RouteToken([string]$token) {
    $t = $token.Trim().ToLowerInvariant()
    if ($t -eq '') { return $true }
    switch -Exact ($t) {
        'enter' { [void](Invoke-Action 'Enter'); return $true }
        'ent'   { [void](Invoke-Action 'Enter'); return $true }
        'e'     { [void](Invoke-Action 'Enter'); return $true }
        'clear' { [void](Invoke-Action 'Clear'); return $true }
        'attn'  { [void](Invoke-Action 'Attn'); return $true }
        'pa1'   { [void](Invoke-Action 'Attn'); return $true }
        'pa2'   { [void](Invoke-Action 'PA(2)'); return $true }
        'tab'   { [void](Invoke-Action 'Tab'); return $true }
        'wait'  { Start-Sleep -Milliseconds 500; return $true }
    }
    if ($t -match '^pf([0-9]{1,2})$') {
        $n = [int]$Matches[1]
        if ($n -ge 1 -and $n -le 24) { [void](Invoke-Action ('PF({0})' -f $n)); return $true }
        return $false
    }
    if ($t -match '^wait:([0-9]+)$') {
        $ms = [int]$Matches[1]
        if ($ms -le 0) { $ms = 300 }
        Start-Sleep -Milliseconds $ms
        return $true
    }
    if ($t.StartsWith('type:')) {
        [void](Invoke-Action ('String("{0}")' -f $token.Substring(5).Trim()))
        return $true
    }
    if ($t -eq 'backtab') { [void](Invoke-Action 'BackTab'); return $true }
    return $false
}

# Execute the configured route (comma separated), stopping at the first prompt.
function Invoke-LogonRoute {
    if (-not $script:S.LogonRoute) { return }
    foreach ($raw in ($script:S.LogonRoute -split ',')) {
        $tok = $raw.Trim()
        if ($tok -eq '') { continue }
        if (-not (Invoke-RouteToken $tok)) {
            Write-Info ("logon route: ignoring unknown step '{0}'" -f $tok)
            continue
        }
        Write-Verbose2 ("route: {0}" -f $tok)
        Start-Sleep -Milliseconds 400
        if ((Get-Screen) -match $script:S.ReadyPattern) { return }
    }
}

# Walk from whatever panel we are on to a TSO command prompt: the explicit route first,
# then PF(3) out of ISPF/menus, Enter through paging markers, error after N identical
# screens.
function Invoke-ReachReady {
    Invoke-LogonRoute
    $prev = ''
    $same = 0
    $limit = $script:S.EnterLimit
    if ($limit -lt 1) { $limit = 3 }

    for ($i = 0; $i -lt 20; $i++) {
        $screen = Get-Screen
        if ($screen -match $script:S.ReadyPattern) { return }
        $rc = Test-LogonFatal
        if ($rc -ne 0) { throw (New-MvsError $script:S.LastError $rc) }

        if (Test-IspfShown) { if (Exit-Ispf 3) { return }; continue }
        if ($screen -match 'TSO Applications') {
            [void](Invoke-Action 'PF(3)'); [void](Wait-Pattern 'READY' 6000); continue
        }
        if ($screen -match '(?m)^\s*\*\*\*\s*$') {
            [void](Invoke-Action 'Enter')
            [void](Wait-Pattern 'READY|\*\*\*|ISPF|LOGON|PASSWORD' 6000)
            continue
        }
        if ($prev -eq $screen) { $same++ } else { $same = 0 }
        if ($same -ge $limit) {
            $hint = ''
            if (-not $script:S.LogonRoute) {
                $hint = " - if this panel needs a specific key, set logon_route (e.g. logon_route = enter,enter,pf3) in .mvs3270"
            }
            throw (New-MvsError ("unexpected screen while reaching READY (no progress after {0} Enters){1}" -f ($limit + 1), $hint) 4)
        }
        $prev = $screen
        [void](Invoke-Action 'Enter')
        Start-Sleep -Milliseconds 350
    }
    throw (New-MvsError ("did not reach TSO READY (ready_pattern='{0}'; set logon_route or ready_pattern in .mvs3270 if this system needs a specific sequence)" -f $script:S.ReadyPattern) 4)
}

function Enter-Ready {
    [void](Invoke-Action 'Clear')
    Start-Sleep -Milliseconds 120
    [void](Invoke-Action 'Enter')
    [void](Wait-Pattern 'READY' 8000)
}

function Start-Logon {
    if ($script:S.Started -and $script:S.LoggedOn) { return }

    # Start/attach first: only then is it known whether this is our own session
    # (log on) or somebody else's (attach: just find READY).
    Start-Session
    if (-not $script:S.Attached) {
        if (Test-LoginHaveScript) {
            Write-Info 'login: running the login script/profile'
            if (-not (Invoke-LoginScript)) {
                if ($script:S.CredsSent) { $script:S.LoggedOn = $true }
                throw (New-MvsError $script:S.LastError 4)
            }
            if (-not ((Get-Screen) -match $script:S.ReadyPattern)) {
                try { Invoke-ReachReady } catch {
                    if ($script:S.CredsSent) { $script:S.LoggedOn = $true }
                    throw
                }
            }
            $script:S.LoginTime = (Get-Date).ToString('HH.mm.ss')
            Write-Progress2 'logon' $script:S.User
            $script:S.LoggedOn = $true
            return
        }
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
            $script:S.CredsSent = $true
            [void](Wait-Pattern 'TSO Applications|Welcome to the TSO|BROADCAST|NOT AUTHORIZED|IN USE|LOGON REJECTED|TOO MANY|ENTER LOGON' 10000)
            $rc = Test-LogonFatal
            if ($rc -ne 0) { throw (New-MvsError $script:S.LastError $rc) }
        }

        # Welcome text, broadcasts, a menu, ISPF: the route and the walk know the shapes.
        try {
            Invoke-ReachReady
        } catch {
            # the password was accepted, so a TSO session exists: let Stop-Logon try to end
            # it instead of leaving the userid stranded (IKT108I, then "IN USE" forever)
            if ($script:S.CredsSent) { $script:S.LoggedOn = $true }
            throw
        }
    }

    # Borrowed session: it is already logged on, all that is missing is a READY prompt. Same
    # walk as the bash attach branch - PF(3) out of a menu, then Clear+Enter (a "***" welcome
    # screen becomes READY that way). PF(3) alone is not enough, and on a menu it means
    # LOGOFF, which is how a borrowed session used to end up logged off.
    if ($script:S.Attached) {
        $i = 0
        while ($i -lt 3 -and -not ((Get-Screen) -match $script:S.ReadyPattern)) {
            [void](Invoke-Action 'PF(3)')
            Start-Sleep -Milliseconds 300
            $i++
        }
        if (-not ((Get-Screen) -match $script:S.ReadyPattern)) { Enter-Ready }
        if (-not ((Get-Screen) -match $script:S.ReadyPattern)) {
            $script:S.LastError = 'attached session is not at TSO READY - log on (and reach READY) in that emulator first'
            throw (New-MvsError $script:S.LastError 4)
        }
        $script:S.LoginTime = (Get-Date).ToString('HH.mm.ss')
        $script:S.LoggedOn = $true
        return
    }

    $script:S.LoginTime = (Get-Date).ToString('HH.mm.ss')
    Write-Progress2 'logon' $script:S.User
    if (-not ((Get-Screen) -match $script:S.ReadyPattern)) {
        [void](Invoke-Action 'PF(3)')
        [void](Wait-Pattern $script:S.ReadyPattern 5000)
    }
    if (-not ((Get-Screen) -match $script:S.ReadyPattern)) {
        [void](Invoke-Action 'PF(3)')
        if (-not (Wait-Pattern $script:S.ReadyPattern 5000)) {
            $script:S.LastError = ("did not reach TSO READY (ready_pattern='{0}')" -f $script:S.ReadyPattern)
            $script:S.LoggedOn = $true
            throw (New-MvsError $script:S.LastError 4)
        }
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
    $loggedOffPat = $script:S.LoggedOffPattern
    $screenWait = 4000
    if (Test-HttpConsole) { $screenWait = 2000 }
    $ok = $false
    try {
        [void](Invoke-Action 'Attn')
        # LOGOFF is a TSO command: from ISPF it just lands in the Option field and the
        # session is left behind when the connection closes
        try {
            if (-not ((Get-Screen) -match $script:S.ReadyPattern)) { [void](Exit-Ispf 3) }
        } catch { }
        [void](Invoke-Action 'Clear')
        Start-Sleep -Milliseconds 100
        [void](Invoke-Action ('String("{0}")' -f $script:S.LogoffCommand))
        [void](Invoke-Action 'Enter')
        Start-Sleep -Milliseconds 300
        if (Get-HostLogoffSeen) { $ok = $true }
        elseif (Wait-Pattern $loggedOffPat $screenWait) { $ok = $true }
        if (-not $ok) {
            [void](Invoke-Action 'Clear')
            Start-Sleep -Milliseconds 100
            [void](Invoke-Action ('String("{0}")' -f $script:S.LogoffCommand))
            [void](Invoke-Action 'Enter')
            Start-Sleep -Milliseconds 300
            if (Get-HostLogoffSeen) { $ok = $true }
            elseif (Wait-Pattern $loggedOffPat $screenWait) { $ok = $true }
        }
        if (-not $ok) {
            Add-ScreenSnapshot
            Write-Progress2 'fail' ('logoff {0} not confirmed - the userid may still be logged on' -f $script:S.User)
            if (Test-HttpConsole) {
                Write-Info ("WARNING: {0} may still be logged on - check for a stranded session" -f $script:S.User)
            } else {
                Write-Info "WARNING: logoff could not be verified (no HTTP console); if the userid is now IN USE, clear TSO with 'P TSO' + 'S TSO'"
            }
        }
    } catch {
        Write-Info ("WARNING: logoff failed: {0}" -f $_.Exception.Message)
    }
    Write-Progress2 'logoff' $script:S.User
    $script:S.LoggedOn = $false
}

# An error carrying an exit code, so callers can distinguish a conflict (6) from a
# transfer failure (5) without matching message text.
function New-MvsError([string]$message, [int]$code = 1) {
    $ex = New-Object System.Exception $message
    $ex.Data['mvsCode'] = $code
    return $ex
}

# Does the host object exist? Returns $true/$false, or $null when the probing command did not
# give a usable answer (callers then keep the old transfer-based path). A receive-transfer for
# a member that is not there just waits on the host until the transfer timeout, so a brand-new
# local member must not be probed that way.
function Test-HostObjectExists([string]$spec) {
    $ds = $spec
    $mem = ''
    if ($spec -match '^(.+)\((.+)\)$') { $ds = $Matches[1]; $mem = $Matches[2] }
    $out = ''
    try {
        if ($mem) { $out = Invoke-TsoCommand ("LISTDS '{0}' MEMBERS" -f $ds) }
        else { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds) }
    } catch { return $null }
    if (-not $out) { return $null }
    if ($out -match 'NOT FOUND|NOT CATALOGED|IKJ56') { return $false }
    if ($out -notmatch '--RECFM') { return $null }
    if (-not $mem) { return $true }
    return (@(Get-MemberNames $out) -contains $mem)
}

# Canonical text form used for hashing and uploads: CRLF/lone CR become LF, trailing blanks
# are dropped (MVS fixed records are blank-padded and IND$FILE's GET drops them), and the
# content ends with LF. Without this a local member with trailing spaces uploaded fine but
# the verify download hashed differently ("uploaded copy does not match").
function Get-CanonicalText([string]$text) {
    $text = $text -replace "`r`n", "`n" -replace "`r", "`n"
    $text = [regex]::Replace($text, '(?m) +$', '')
    if (-not $text.EndsWith("`n")) { $text += "`n" }
    return $text
}

# The LRECL of the target dataset, or 0 when it could not be read (for example a dataset
# that does not exist yet). MVS truncates records longer than LRECL on IND$FILE upload.
# Cached per dataset for the whole run, and the manifest's DCB is used when it knows it,
# so uploading many members of one PDS costs one LISTDS at most (often none).
function Get-HostDatasetLrecl([string]$spec) {
    if (-not $script:HostLreclCache) { $script:HostLreclCache = @{} }
    $ds = $spec
    if ($spec -match '^(.+)\((.+)\)$') { $ds = $Matches[1] }
    if ($script:HostLreclCache.ContainsKey($ds)) { return $script:HostLreclCache[$ds] }
    $lrecl = 0
    if ($script:M -and $script:M.Manifest -and (Test-Path $script:M.Manifest) -and
        (Get-Command Read-MirrorManifest -ErrorAction SilentlyContinue)) {
        try {
            $state = Read-MirrorManifest
            foreach ($d in $state.Datasets) {
                if ($d.Name -eq $ds) {
                    if ([string]$d.Lrecl -match '^[0-9]+$') { $lrecl = [int]$d.Lrecl }
                    break
                }
            }
        } catch { }
    }
    if ($lrecl -le 0) {
        $out = ''
        try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds) } catch { $out = '' }
        if ($out -and $out -notmatch 'NOT FOUND|NOT CATALOGED|IKJ56') {
            $lines = $out -split "`n"
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match '--RECFM-LRECL-BLKSIZE-DSORG' -and $i + 1 -lt $lines.Count) {
                    if ($lines[$i + 1] -match '^\s*[A-Z0-9]+\s+([0-9]+)') { $lrecl = [int]$Matches[1] }
                    break
                }
            }
        }
    }
    $script:HostLreclCache[$ds] = $lrecl
    return $lrecl
}

function Send-FileGuarded([string]$spec, [string]$file, [string]$expectHash, [bool]$force, [bool]$twoPhase) {
    if (Test-BinaryContent $file) {
        throw (New-MvsError ("refusing to upload {0}: the local file is not text (binary members are not supported)" -f $spec) 5)
    }
    $normalized = New-TempPath
    Write-TextFileLf $normalized (Get-NormalizedText $file)
    $localHash = Get-LocalHash $normalized
    $hasRemote = $false
    $mode = 'direct'

    try {
        Start-Logon

        # MVS silently truncates records longer than the dataset LRECL, which used to show up
        # as an opaque hash mismatch after the temp member was already uploaded.
        if ($twoPhase -and $spec -match '^(.+)\((.+)\)$') {
            $lrecl = Get-HostDatasetLrecl $spec
            if ($lrecl -gt 0) {
                $lines = [Text.Encoding]::GetEncoding(28591).GetString((Read-AllBytes $normalized)) -split "`n"
                for ($i = 0; $i -lt $lines.Count; $i++) {
                    if ($lines[$i].Length -gt $lrecl) {
                        throw (New-MvsError ("{0}: skipped - line {1} is {2} characters, dataset LRECL is {3}; MVS would truncate it" -f `
                            $spec, ($i + 1), $lines[$i].Length, $lrecl) 5)
                    }
                }
            }
        }

        # conflict guard. A brand-new local file has no expected hash: ask the catalog
        # whether the host object exists before trying to fetch it, so a new member does not
        # sit in a failed transfer/retry/timeout.
        $remoteHash = $null
        $probeRemote = $true
        if (-not $expectHash -or $expectHash -eq '-') {
            $exists = Test-HostObjectExists $spec
            if ($exists -eq $false) { $probeRemote = $false }
        }
        if ($probeRemote) {
            try { $remoteHash = Get-RemoteHash $spec } catch { $remoteHash = $null }
        }
        if ($remoteHash) {
            $hasRemote = $true
            $remoteCopy = New-TempPath
            try {
                Transfer-Get $spec $remoteCopy
                if (Test-BinaryContent $remoteCopy) {
                    throw (New-MvsError ("refusing to overwrite {0}: the host copy is not a text member" -f $spec) 5)
                }
            } finally { Remove-Item -Force $remoteCopy -ErrorAction SilentlyContinue }

            if (-not $force -and $expectHash -and $expectHash -ne '-' -and $remoteHash -ne $expectHash.ToLowerInvariant()) {
                $msg = ("conflict: {0} changed on the host (expected {1}, actual {2})" -f $spec, $expectHash, $remoteHash)
                if ($script:Json) {
                    Write-Output (ConvertTo-JsonCompact ([ordered]@{ error = 'conflict'; name = $spec
                        expected = $expectHash; actual = $remoteHash }))
                }
                throw (New-MvsError $msg 6)
            }
            # backup of what we are about to replace
            try {
                $dir = Join-Path $script:S.CacheDir ('backups/{0}/{1}' -f $script:S.Host, $script:S.User)
                if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
                $safe = ($spec -replace '[()]', '_')
                $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
                $tmpBackup = New-TempPath
                Transfer-Get $spec $tmpBackup
                Copy-Item -Force $tmpBackup (Join-Path $dir ('{0}.{1}.{2}' -f $safe, $stamp, $remoteHash.Substring(0, 12)))
                Remove-Item -Force $tmpBackup -ErrorAction SilentlyContinue
            } catch { }
        } elseif (-not $force -and $expectHash -and $expectHash -ne '-') {
            throw (New-MvsError ("conflict: {0} does not exist on the host (nothing to overwrite)" -f $spec) 6)
        }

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
                Add-Log ("verify failed: local={0} remote={1} (member {2})" -f $localHash, $verify, $tempSpec)
                throw (New-MvsError ("two-phase write failed: uploaded copy does not match {0} (local {1}, remote {2})" -f `
                    $file, $localHash.Substring(0, 12), $verify.Substring(0, 12)) 5)
            }
            if ($hasRemote) {
                $r = Invoke-TsoCommand ("RENAME '{0}' '{1}({2})'" -f $spec, $ds, $bakMember)
                if ($r -match 'ALREADY EXISTS|NOT FOUND|INVALID|NOT AUTHORIZED') {
                    try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $tempSpec) } catch { }
                    throw (New-MvsError ("two-phase write failed: cannot create backup member ({0})" -f $r) 5)
                }
            }
            $r = Invoke-TsoCommand ("RENAME '{0}' '{1}'" -f $tempSpec, $spec)
            if ($r -match 'ALREADY EXISTS|NOT FOUND|INVALID|NOT AUTHORIZED') {
                if ($hasRemote) { $null = Invoke-TsoCommand ("RENAME '{0}({1})' '{2}'" -f $ds, $bakMember, $spec) }
                try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $tempSpec) } catch { }
                throw (New-MvsError ("two-phase write failed: rename failed ({0})" -f $r) 5)
            }
            if ($hasRemote) { try { $null = Invoke-TsoCommand ("DELETE '{0}({1})'" -f $ds, $bakMember) } catch { } }
        } else {
            Transfer-Put $spec $normalized
        }
    } finally {
        Remove-Item -Force $normalized -ErrorAction SilentlyContinue
    }
    return @{ Mode = $mode; Sha = $localHash }
}

# ------------------------------------------------------------------ shared helpers
function ConvertTo-JsonCompact($obj) { return ($obj | ConvertTo-Json -Compress -Depth 6) }

function Emit-Error([string]$message, [int]$code) {
    Write-Diag $message
    [Console]::Error.WriteLine($message)
    [Console]::Error.WriteLine(('details: mvs.ps1 log'))
    exit $code
}

function Require-Password {
    if ($script:S.Attach -ne 0) { return }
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
    $bytes = Read-AllBytes $path
    $text = [Text.Encoding]::GetEncoding(28591).GetString($bytes)   # latin1: byte-preserving
    return (Get-CanonicalText $text)
}

function Write-TextFileLf([string]$path, [string]$text) {
    if (-not $text.EndsWith("`n")) { $text += "`n" }
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}

function New-TempPath { return [IO.Path]::Combine([IO.Path]::GetTempPath(), 'mvs' + [Guid]::NewGuid().ToString('N') + '.tmp') }

# ------------------------------------------------------------------ listing parsers
# LISTC names and LISTDS member lists: needed by the CLI and by the mirror library.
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

# ------------------------------------------------------------------ login script
# Replaces the built-in logon flow. One action per line; the text after the first ':'
# is the argument, so "type:LOGON APPLID(TSOX)" needs no quoting. '#' starts a comment.
# Tokens: wait:<regex>[:<ms>] | wait:<ms> | sleep:<ms> | type:<text> | field:<r>,<c>:<text>
#         | enter | pf<n> | pa1/attn | pa2 | clear | tab | backtab
# Substitutions: ${USER} ${USERID} ${PASS} ${PASSWORD} ${APPLID} ${HOST}
function Invoke-LoginSubst([string]$text) {
    if (-not $text) { return '' }
    $t = $text
    $t = $t.Replace('${USER}', $script:S.User).Replace('${USERID}', $script:S.User)
    $t = $t.Replace('${PASS}', $script:S.Pass).Replace('${PASSWORD}', $script:S.Pass)
    $t = $t.Replace('${APPLID}', $script:S.Applid).Replace('${HOST}', $script:S.Host)
    return $t
}

function Get-LoginProfileLines([string]$profile) {
    switch ($profile) {
        'tk4' { }
        'tsoe' { }
        'tk5' { }
        default {
            if ($profile -ne 'tk4' -and $profile -ne 'tsoe' -and $profile -ne 'tk5' -and $profile -ne 'vtam_applid') {
                Write-Info ("login: unknown profile '{0}'" -f $profile); return @()
            }
        }
    }
    $base = @(
        'wait:IKJ56700A|ENTER USERID|Logon ===>'
        'type:${USER}'
        'enter'
        'wait:PASSWORD'
        'type:${PASS}'
        'enter'
        'wait:READY|ISPF|TSO Applications|BROADCAST'
    )
    if ($profile -eq 'vtam_applid') {
        return @(
            'wait:VTAM|Logon ===>|USS|TSO'
            'type:LOGON APPLID(${APPLID})'
            'enter'
            'wait:IKJ56700A|ENTER USERID|PASSWORD|Logon'
        ) + $base
    }
    return $base
}

function Get-LoginScriptLines {
    if ($script:S.LoginScript -and (Test-Path $script:S.LoginScript)) {
        $out = @()
        foreach ($line in (Get-Content $script:S.LoginScript -Encoding UTF8)) {
            $l = ($line -replace '#.*$', '').Trim()
            if ($l) { $out += $l }
        }
        return $out
    }
    if ($script:S.LoginProfile -and $script:S.LoginProfile -ne 'none') {
        return (Get-LoginProfileLines $script:S.LoginProfile)
    }
    return @()
}

function Test-LoginHaveScript { return (@(Get-LoginScriptLines).Count -gt 0) }

function Invoke-LoginAction([string]$line, [int]$n) {
    $verb = $line
    $arg = ''
    $idx = $line.IndexOf(':')
    if ($idx -ge 0) { $verb = $line.Substring(0, $idx); $arg = $line.Substring($idx + 1) }

    switch ($verb.ToLowerInvariant()) {
        'wait' {
            if ($arg -match '^\d+$') { Start-Sleep -Milliseconds ([int]$arg); return $true }
            $pat = $arg; $ms = $script:S.LoginTimeout
            if ($arg -match '^(.+):(\d+)$') { $pat = $Matches[1]; $ms = [int]$Matches[2] }
            $pat = Invoke-LoginSubst $pat
            if (Wait-Pattern $pat $ms) { return $true }
            $script:S.LastError = ("login script step {0}: nothing matched /{1}/ within {2}ms" -f $n, $pat, $ms)
            return $false
        }
        'sleep' {
            $ms = 500
            if ($arg -match '^\d+$') { $ms = [int]$arg }
            Start-Sleep -Milliseconds $ms
            return $true
        }
        'type' {
            $text = Invoke-LoginSubst $arg
            if ($arg -match '\$\{PASS(WORD)?\}') { $script:S.CredsSent = $true }
            [void](Invoke-Action ('String("{0}")' -f $text))
            return $true
        }
        'field' {
            if ($arg -match '^(\d+),(\d+):(.*)$') {
                $row = $Matches[1]; $col = $Matches[2]; $text = Invoke-LoginSubst $Matches[3]
                [void](Invoke-Action ("MoveCursor({0},{1})" -f $row, $col))
                [void](Invoke-Action ('String("{0}")' -f $text))
                return $true
            }
            $script:S.LastError = ("login script step {0}: expected field:<row>,<col>:<text>" -f $n)
            return $false
        }
        'enter'   { [void](Invoke-Action 'Enter'); return $true }
        'ent'     { [void](Invoke-Action 'Enter'); return $true }
        'e'       { [void](Invoke-Action 'Enter'); return $true }
        'clear'   { [void](Invoke-Action 'Clear'); return $true }
        'clr'     { [void](Invoke-Action 'Clear'); return $true }
        'attn'    { [void](Invoke-Action 'Attn'); return $true }
        'pa1'     { [void](Invoke-Action 'Attn'); return $true }
        'pa2'     { [void](Invoke-Action 'PA(2)'); return $true }
        'tab'     { [void](Invoke-Action 'Tab'); return $true }
        'backtab' { [void](Invoke-Action 'BackTab'); return $true }
        'btab'    { [void](Invoke-Action 'BackTab'); return $true }
        default {
            if ($verb -match '^pf(\d{1,2})$') {
                $pn = [int]$Matches[1]
                if ($pn -ge 1 -and $pn -le 24) { [void](Invoke-Action ("PF({0})" -f $pn)); return $true }
            }
            $script:S.LastError = ("login script step {0}: unknown action '{1}'" -f $n, $line)
            return $false
        }
    }
}

function Invoke-LoginScript {
    $n = 0
    foreach ($line in (Get-LoginScriptLines)) {
        $n++
        if (-not (Invoke-LoginAction $line $n)) { Write-Diag $script:S.LastError; return $false }
        Write-Verbose2 ("login step {0}: {1}" -f $n, $line)
        if ($line -match '\$\{PASS(WORD)?\}') { $script:S.CredsSent = $true }
    }
    return $true
}

# ------------------------------------------------------------------ TSO
function Invoke-TsoCommand([string]$command) {
    Start-Logon
    Write-Progress2 'tso' $command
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

# Windows: wc3270/s3270 keeps the file it just wrote open for a while (and wc3270's transfer
# may still be running when the script action returns). Unless the file is read with a
# matching share mode, an immediate read fails with "the process cannot access the file".
# Wait for the transfer to reach keyboard unlock, then for the writer to release the file.
function Wait-TransferUnlock([int]$timeoutMs = 30000) {
    try { [void](Invoke-Action ('Wait({0},Unlock)' -f [int]($timeoutMs / 1000))) } catch { }
}

function Wait-FileReady([string]$path, [int]$timeoutMs = 15000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ($true) {
        try {
            # FileShare.None only succeeds once every writer/reader handle is gone
            $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $fs.Close(); $fs.Dispose()
            return $true
        } catch {
            if ((Get-Date) -gt $deadline) { return $false }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Read-AllBytes([string]$path, [int]$timeoutMs = 20000) {
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ($true) {
        $fs = $null; $ms = $null
        try {
            # ReadWrite sharing lets us read while an antivirus/emulator handle is still open;
            # the real wait for transfer completion happens in Wait-FileReady.
            $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $ms = New-Object IO.MemoryStream
            $buf = New-Object byte[] 65536
            while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) { $ms.Write($buf, 0, $n) }
            return ,($ms.ToArray())
        } catch {
            if ((Get-Date) -gt $deadline) { throw }
            Start-Sleep -Milliseconds 40
        } finally {
            if ($ms) { try { $ms.Dispose() } catch { } }
            if ($fs) { try { $fs.Close(); $fs.Dispose() } catch { } }
        }
    }
}

# When a transfer fails x3270 says just "error"; the reason is on the screen and in its log.
function Get-EmulatorLogPath([string]$kind) {
    $p = Join-Path $script:S.CacheDir ("emulator-{0}.{1}" -f $script:S.ScriptPort, $kind)
    if (Test-Path $p) { return $p }
    $newest = Get-ChildItem $script:S.CacheDir -Filter ("emulator-*." + $kind) -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($newest) { return $newest.FullName }
    return $null
}

function Get-XferDetail {
    $bits = @()
    try {
        # unfiltered: "READY" alone means the host never saw the request
        $screen = @((Get-Screen) -split "`n" | Where-Object { $_.Trim() -ne '' })
        if ($screen.Count) { $bits += ('screen: ' + (($screen | Select-Object -Last 6) -join ' / ').Trim()) }
    } catch { }
    foreach ($kind in @('err', 'out')) {
        try {
            $f = Get-EmulatorLogPath $kind
            if ($f) {
                $emul = @(Get-Content $f | Where-Object { $_.Trim() -ne '' })
                if ($emul.Count) { $bits += ('emulator: ' + (($emul | Select-Object -Last 4) -join ' / ').Trim()) }
            }
        } catch { }
    }
    $line = ($bits -join '; ')
    if ($line.Length -gt 600) { $line = $line.Substring(0, 600) }
    return $line
}

function Write-XferDump([string]$action) {
    $lines = @()
    $lines += ('--- transfer failure ({0}) ---' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
    $lines += ('action: {0}' -f $action)
    $lines += 'screen:'
    try { $lines += @((Get-Screen) -split "`n" | ForEach-Object { $_.TrimEnd() }) } catch { }
    foreach ($kind in @('err', 'out')) {
        $f = Get-EmulatorLogPath $kind
        if ($f) { $lines += ('emulator {0} ({1}):' -f $kind, $f); $lines += @(Get-Content $f -ErrorAction SilentlyContinue | Select-Object -Last 20) }
    }
    $trace = Join-Path $script:S.CacheDir ('trace-{0}.log' -f $script:S.ScriptPort)
    if (Test-Path $trace) { $lines += 'trace (last 40):'; $lines += @(Get-Content $trace | Select-Object -Last 40) }
    $lines += '--- end ---'
    Add-Log ($lines -join "`n")
}

function Transfer-Get([string]$spec, [string]$localFile) {
    Write-Progress2 'get' $spec
    Enter-Ready
    if (Test-Path $localFile) { Remove-Item -Force $localFile }
    $arg = Format-TransferOption 'HostFile' ("'{0}'" -f $spec)
    $action = 'Transfer(Direction=receive,{0},LocalFile={1},Mode=ascii,Cr=remove,Exist=replace)' -f $arg, $localFile
    [void](Invoke-Action $action)
    if ($script:S.LastError) {
        # a failed transfer can leave a panel behind, and then every later transfer says just
        # "error": get back to the command prompt and try once more
        Write-Progress2 'note' ('retrying {0} after a failed transfer' -f $spec)
        Add-Log ('transfer of {0} failed ({1}); escaping and retrying' -f $spec, $script:S.LastError)
        $first = $script:S.LastError
        Enter-Ready
        if (Test-Path $localFile) { Remove-Item -Force $localFile -ErrorAction SilentlyContinue }
        [void](Invoke-Action $action)
        if ($script:S.LastError) {
            Write-XferDump $action
            $detail = Get-XferDetail
            $msg = 'transfer failed: {0}{1}' -f $first, $(if ($detail) { ' - ' + $detail } else { '' })
            Add-Log ('transfer of {0} failed: {1}' -f $spec, $msg)
            throw $msg
        }
    }
    # the emulator may still be flushing; wait for the transfer to unlock and the file to close
    Wait-TransferUnlock
    if (-not (Wait-FileReady $localFile)) {
        throw ("transfer failed: the emulator is still holding {0}" -f $localFile)
    }
}

function Transfer-Put([string]$spec, [string]$localFile) {
    Write-Progress2 'put' $spec
    Enter-Ready
    $arg = Format-TransferOption 'HostFile' ("'{0}'" -f $spec)
    $action = 'Transfer(Direction=send,{0},LocalFile={1},Mode=ascii,Cr=remove,Exist=replace)' -f $arg, $localFile
    [void](Invoke-Action $action)
    if ($script:S.LastError) {
        # a failed transfer can leave a panel behind, and then every later transfer says just
        # "error": get back to the command prompt and try once more
        Write-Progress2 'note' ('retrying {0} after a failed transfer' -f $spec)
        Add-Log ('transfer of {0} failed ({1}); escaping and retrying' -f $spec, $script:S.LastError)
        $first = $script:S.LastError
        Enter-Ready
        # only a receive creates/overwrites localFile; deleting it before a send retry threw
        # away the file we were trying to upload
        if ($action -match '^Transfer\(Direction=receive' -and (Test-Path $localFile)) {
            Remove-Item -Force $localFile -ErrorAction SilentlyContinue
        }
        [void](Invoke-Action $action)
        if ($script:S.LastError) {
            Write-XferDump $action
            $detail = Get-XferDetail
            $msg = 'transfer failed: {0}{1}' -f $first, $(if ($detail) { ' - ' + $detail } else { '' })
            Add-Log ('transfer of {0} failed: {1}' -f $spec, $msg)
            throw $msg
        }
    }
    Wait-TransferUnlock
    # The upload has already been accepted by the host. Waiting for the local file to be free
    # is good manners (the next step may rewrite it) but a failure here is NOT a failed
    # transfer: an indexer, a virus scanner or an editor holding the file would otherwise turn
    # a successful put into "transfer failed" after 15 s.
    if (-not (Wait-FileReady $localFile 5000)) {
        Add-Log ('note: {0} is still open in another process after the upload (not an error)' -f $localFile)
    }
}

function Get-RemoteHash([string]$spec) {
    $tmp = [IO.Path]::GetTempFileName()
    try {
        Transfer-Get $spec $tmp
        return Get-LocalHash $tmp
    } finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }
}

# The hash convention is the sha256 of the canonical text (LF-normalised, trailing spaces
# dropped, trailing LF) - the same thing the bash side and the plugin compute. s3270.exe on
# Windows can hand us CRLF, and MVS fixed records blank-pad / IND$FILE GET drops trailing
# blanks, so hashing raw bytes made a perfectly good upload fail its own verify.
function Get-LocalHash([string]$path) {
    $text = [Text.Encoding]::GetEncoding(28591).GetString((Read-AllBytes $path))
    $bytes = [Text.Encoding]::GetEncoding(28591).GetBytes((Get-CanonicalText $text))
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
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
        $null = Invoke-WebRequest -Uri $url -Method Get -UseBasicParsing -TimeoutSec 2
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
    $bytes = Read-AllBytes $deckFile
    $stream.Write($bytes, 0, $bytes.Length)
    $eof = [Text.Encoding]::ASCII.GetBytes("/*EOF`n")
    $stream.Write($eof, 0, $eof.Length)
    $stream.Flush()
    $stream.Dispose(); $client.Dispose()
    Write-Info ("submitted {0} to {1}:3505" -f (Split-Path $deckFile -Leaf), $script:S.Host)
}

# ------------------------------------------------------------------ stuck userid
# A TSO session whose terminal disappeared stays "WAITING FOR RECONNECT" and the userid
# answers IN USE; JES2 reports it as NON-CANCELABLE. The only way back is to stop and
# restart the TCAS/TSO started task, which has to be done on the console:
#   P TSO      -> IKT010D  n USERS ACTIVE, REPLY 'SIC' OR 'FSTOP'
#   R nn,SIC   -> sessions ended (may ask again: IKT012D - reply 'U')
#   S TSO      -> TCAS ACCEPTING LOGONS
function Get-ReplyId([string[]]$lines) {
    $id = ''
    foreach ($l in $lines) {
        if ($l -match '\*([0-9]{2})\s+IKT[0-9]{3}D') { $id = $Matches[1] }
    }
    return $id
}

function Get-ReplyKind([string[]]$lines) {
    $kind = ''
    foreach ($l in $lines) {
        if ($l -match 'IKT([0-9]{3})D') { $kind = 'IKT' + $Matches[1] + 'D' }
    }
    return $kind
}

function Invoke-HttpConsoleRaw([string]$command) {
    if (-not (Test-HttpConsole)) { return @() }
    $url = 'http://{0}:{1}/cgi-bin/tasks/syslog' -f $script:S.Host, $script:S.Http
    $body = 'command=' + [Uri]::EscapeDataString($command)
    try {
        $resp = Invoke-WebRequest -Uri $url -Method Post -Body $body -UseBasicParsing -TimeoutSec 15
        return (($resp.Content -replace "`0", '') -split "`n")
    } catch { return @() }
}

# The console POST returns the page tail, so everything here looks only at the lines after
# the command echo - otherwise yesterday's "IEF403I TSO - STARTED" matches.
function Get-ConsoleReply([string]$command) {
    $lines = Invoke-HttpConsoleRaw $command
    $out = New-Object System.Collections.ArrayList
    $seen = $false
    foreach ($l in $lines) {
        if ($l -match 'input entered for console') { $seen = $true; continue }
        if ($seen) { [void]$out.Add($l) }
    }
    return $out.ToArray()
}

function Test-TsoActive {
    # Only the started-task row ("TSO  TSO  STEP1 ...") means it is up: the
    # "MAX VTAM TSO USERS" counter and "TIME SHARING USERS" stay behind after it ends.
    $reply = Get-ConsoleReply '/D A,L'
    foreach ($l in $reply) {
        if ($l -match '^\s*/?\s*TSO\s+TSO\b') { return $true }
        if ($l -match '^\s*TSO\s+TSO\s+STEP') { return $true }
    }
    return $false
}

function Get-TsoAnswers {
    $answered = @{}
    for ($i = 0; $i -lt 12; $i++) {
        $reply = Get-ConsoleReply '/D R'
        $id = ''
        foreach ($l in $reply) {
            if ($l -match '\*([0-9]{2})\s+IKT[0-9]{3}D') {
                if (-not $answered.ContainsKey($Matches[1])) { $id = $Matches[1] }
            }
        }
        if (-not $id) { return $true }
        $answered[$id] = $true
        $kind = Get-ReplyKind $reply
        if ($kind -eq 'IKT012D') {
            Write-Verbose2 ("reply {0}: U (termination)" -f $id)
            [void](Invoke-HttpConsoleRaw ("/R {0},U" -f $id))
        } else {
            Write-Verbose2 ("reply {0}: SIC ({1})" -f $id, $kind)
            [void](Invoke-HttpConsoleRaw ("/R {0},SIC" -f $id))
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Invoke-Recover {
    if (-not (Test-HttpConsole)) {
        Emit-Error ("recover needs the Hercules console at http://{0}:{1}/ - set http in .mvs3270" -f $script:S.Host, $script:S.Http) 2
    }
    [void](Invoke-HttpConsoleRaw '/P TSO')
    Start-Sleep -Seconds 1
    if (-not (Get-TsoAnswers)) {
        Emit-Error ("TSO did not accept a reply - check the console at http://{0}:{1}/" -f $script:S.Host, $script:S.Http) 1
    }
    $stopped = $false
    for ($i = 0; $i -lt 20; $i++) {
        if (-not (Test-TsoActive)) { $stopped = $true; break }
        [void](Get-TsoAnswers)
        Start-Sleep -Seconds 1
    }
    if (-not $stopped) {
        Emit-Error ("TSO did not stop (still active after 20s) - see the console at http://{0}:{1}/" -f $script:S.Host, $script:S.Http) 1
    }
    [void](Invoke-HttpConsoleRaw '/S TSO')
    Start-Sleep -Seconds 2
    [void](Get-TsoAnswers)
    for ($i = 0; $i -lt 20; $i++) {
        if (Test-TsoActive) { Write-Output 'TSO restarted - logon should work now'; return }
        Start-Sleep -Seconds 1
    }
    Emit-Error ("TSO did not come back - check the console at http://{0}:{1}/" -f $script:S.Host, $script:S.Http) 1
}

# ------------------------------------------------------------------ dataset creation
# TSO cannot express a DCB that fits in the command line here (TK5 rejects RECFM/LRECL with
# "INVALID KEYWORD", and a command cannot be continued past ~78 columns), so creation is
# layered: plain ALLOCATE -> reduced ALLOCATE -> a JCL job. The job needs VOL=REF: a batch
# job has no default volume and a NEW dataset without one fails at allocation time.
# A carrier has to hold 80-byte JCL: PO with RECFM=FB, LRECL=80. A load library looks like a
# PDS and is not one for this purpose ("RECORD LENGTH OF DATA SET ... NOT 80").
function Test-CarrierUsable([string]$ds) {
    $out = ''
    try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds) } catch { return $false }
    if ($out -notmatch '--RECFM' -or $out -match 'NOT FOUND|NOT CATALOGED|IKJ56') { return $false }
    $attrs = Get-ListdsAttrs $out
    if ($attrs.Dsorg -ne 'PO') { return $false }
    if ($attrs.Recfm -notmatch '^FB?$') { return $false }
    if ([string]$attrs.Lrecl -ne '80') { return $false }
    return $true
}

function Get-AllocCarrier {
    if ($env:MVS_ALLOC_CARRIER) { return $env:MVS_ALLOC_CARRIER }
    if ($script:M -and $script:M.Manifest -and (Test-Path $script:M.Manifest)) {
        $state = Read-MirrorManifest
        foreach ($d in $state.Datasets) {
            if ($d.Kind -ne 'PO') { continue }
            if (Test-CarrierUsable $d.Name) { return $d.Name }
        }
    }
    foreach ($cand in @("$($script:S.User).PRACTICE.JCL", "$($script:S.User).JCL", "$($script:S.User).CNTL", 'HERC01.PRACTICE.JCL')) {
        if (Test-CarrierUsable $cand) { return $cand }
    }
    return ''
}

function Test-DatasetUsable([string]$ds) {
    $out = ''
    try { $out = Invoke-TsoCommand ("LISTDS '{0}'" -f $ds) } catch { return $false }
    if ($out -match 'NOT FOUND|NOT CATALOGED|IKJ56') { return $false }
    $lines = $out -split "`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '--RECFM-LRECL-BLKSIZE-DSORG' -and $i + 1 -lt $lines.Count) {
            $attrs = $lines[$i + 1].Trim()
            if ($attrs -match '^\*\*') { return $false }        # created without a DCB
            return [bool]($attrs -match '^[A-Z]')
        }
    }
    return $false
}

function Invoke-AllocJcl([string]$ds, [string]$recfm, [string]$lrecl, [string]$blksize,
                         [string]$space, [string]$dir, [string]$job) {
    $carrier = Get-AllocCarrier
    if (-not $carrier) {
        $script:S.LastError = 'no carrier PDS to submit the allocation JCL from (set MVS_ALLOC_CARRIER)'
        return $false
    }
    $volref = $carrier
    if ($env:MVS_ALLOC_VOLREF) { $volref = $env:MVS_ALLOC_VOLREF }
    $member = 'A' + ([Guid]::NewGuid().ToString('N')).Substring(0, 6).ToUpperInvariant()
    $sp = $space -split ','
    $sp1 = '1'; $sp2 = '1'
    if ($sp.Count -ge 1 -and $sp[0]) { $sp1 = $sp[0] }
    if ($sp.Count -ge 2 -and $sp[1]) { $sp2 = $sp[1] }

    $jcl = @()
    $jcl += ('//{0} JOB (ACCT),''ALLOC''' -f $job)
    $jcl += '//S1       EXEC PGM=IEFBR14'
    $jcl += ('//DD1      DD DSN={0},DISP=(NEW,CATLG,DELETE),' -f $ds)
    $jcl += ('//            VOL=REF={0},' -f $volref)
    if ($dir) { $jcl += ('//            SPACE=(TRK,({0},{1},{2}),RLSE),' -f $sp1, $sp2, $dir) }
    else      { $jcl += ('//            SPACE=(TRK,({0},{1}),RLSE),' -f $sp1, $sp2) }
    $jcl += ('//            DCB=(RECFM={0},LRECL={1},BLKSIZE={2})' -f $recfm, $lrecl, $blksize)

    $tmp = New-TempPath
    $memberSpec = '{0}({1})' -f $carrier, $member
    try {
        Write-TextFileLf $tmp ($jcl -join "`n")
        try { Transfer-Put $memberSpec $tmp } catch {
            $script:S.LastError = ("cannot write the allocation JCL into {0}" -f $carrier)
            return $false
        }
    } finally { Remove-Item -Force $tmp -ErrorAction SilentlyContinue }

    $out = ''
    try { $out = Invoke-TsoCommand ("SUBMIT '{0}'" -f $memberSpec) } catch { }
    try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $memberSpec) } catch { }
    if ($out -notmatch 'SUBMITTED') {
        $script:S.LastError = 'SUBMIT did not accept the allocation JCL'
        return $false
    }

    for ($i = 0; $i -lt 40; $i++) {
        if (Test-HttpConsole) {
            $tail = (Get-ConsoleTail 200) -join "`n"
            if ($tail -match ('IEF404I ' + $job) -or $tail -match ('IEF45[23]I ' + $job)) { break }
        }
        Start-Sleep -Seconds 1
    }
    if (Test-HttpConsole) {
        $tail = (Get-ConsoleTail 200) -join "`n"
        if ($tail -match ('IEF45[23]I ' + $job)) {
            $script:S.LastError = 'the allocation job failed (JCL error)'
            return $false
        }
    }
    if (Test-DatasetUsable $ds) {
        Add-Log ("allocated {0} via JCL ({1} LRECL={2} BLKSIZE={3})" -f $ds, $recfm, $lrecl, $blksize)
        return $true
    }
    $script:S.LastError = ("the allocation job did not create {0}" -f $ds)
    return $false
}

# Create a dataset. $true when it exists afterwards with a usable DCB.
function New-MvsDataset([string]$ds, [string]$recfm = 'FB', [string]$lrecl = '80',
                        [string]$blksize = '800', [string]$space = '1,1',
                        [string]$dir = '10', [bool]$sequential = $false) {
    $name = $ds.ToUpperInvariant()
    Start-Logon
    $full = ''
    $reduced = ''
    if ($sequential) {
        $full = ("ALLOCATE DATASET('{0}') NEW CATALOG SPACE({1}) TRACKS DSORG(PS) RECFM({2}) LRECL({3}) BLKSIZE({4})" -f $name, $space, $recfm, $lrecl, $blksize)
        $reduced = ("ALLOCATE DATASET('{0}') NEW CATALOG SPACE({1}) TRACKS BLKSIZE({2})" -f $name, $space, $blksize)
    } else {
        $full = ("ALLOCATE DATASET('{0}') NEW CATALOG SPACE({1}) TRACKS DIR({2}) RECFM({3}) LRECL({4}) BLKSIZE({5})" -f $name, $space, $dir, $recfm, $lrecl, $blksize)
        $reduced = ("ALLOCATE DATASET('{0}') NEW CATALOG SPACE({1}) TRACKS DIR({2}) BLKSIZE({3})" -f $name, $space, $dir, $blksize)
    }

    foreach ($attempt in @($full, $reduced)) {
        if ($attempt.Length -gt 78) { continue }        # TSO cannot take it; never truncate
        $out = ''
        try { $out = Invoke-TsoCommand $attempt } catch { $out = $_.Exception.Message }
        if ($out -match 'INVALID|REENTER|IKJ5625[0-9]I|DUPLICATE|NOT AUTHORIZED') {
            try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $name) } catch { }
            continue
        }
        if (Test-DatasetUsable $name) {
            Add-Log ("allocated {0} ({1} LRECL={2} BLKSIZE={3})" -f $name, $recfm, $lrecl, $blksize)
            return $true
        }
        try { $null = Invoke-TsoCommand ("DELETE '{0}'" -f $name) } catch { }
    }

    $job = 'AL' + ([Guid]::NewGuid().ToString('N')).Substring(0, 5).ToUpperInvariant()
    $dirArg = ''
    if (-not $sequential) { $dirArg = $dir }
    return (Invoke-AllocJcl $name $recfm $lrecl $blksize $space $dirArg $job)
}

# ------------------------------------------------------------------ project file
# Walk up from the working directory for .mvs3270 / .mvs3270rc, the same rule the plugin
# and the bash CLI use, so `mvs export` inside a project folder needs no --config.
function Find-ProjectFile {
    $dir = (Get-Location).Path
    while ($true) {
        foreach ($name in @('.mvs3270', '.mvs3270rc')) {
            $p = Join-Path $dir $name
            if (Test-Path $p) { return $p }
        }
        $parent = Split-Path $dir -Parent
        if (-not $parent -or $parent -eq $dir) { return '' }
        $dir = $parent
    }
}
