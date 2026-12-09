# Offline test for the PowerShell mirror (lib/mvs3270-mirror.ps1).
#
# Same idea as test/mirror.sh: a directory tree plays MVS, and the host-facing functions
# are replaced by fakes that read/write it. No 3270, no credentials, ~2 s.
#
#   pwsh -NoProfile -File test/mirror-ps.ps1
param()

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
. (Join-Path $here 'lib/mvs3270-core.ps1')
. (Join-Path $here 'lib/mvs3270-mirror.ps1')

$work = Join-Path ([IO.Path]::GetTempPath()) ('mvsps-' + [Guid]::NewGuid().ToString('N'))
$fake = Join-Path $work 'host'
New-Item -ItemType Directory -Path $fake -Force | Out-Null
$proj = Join-Path $work 'proj'
New-Item -ItemType Directory -Path $proj -Force | Out-Null
$script:S.CacheDir = Join-Path $work 'cache'
New-Item -ItemType Directory -Path $script:S.CacheDir -Force | Out-Null

$pass = 0; $fail = 0
function Check([string]$label, [bool]$ok) {
    if ($ok) { $script:count++; Write-Output ("  ok   " + $label) }
    else { $script:failed++; Write-Output ("  FAIL " + $label) }
}
$script:count = 0; $script:failed = 0

# ------------------------------------------------------- a file the emulator still holds
# On Windows s3270 keeps the just-written file open for a moment; reading it straight away used
# to fail with "the process cannot access the file" and the member was reported as failed.
$locked = Join-Path $work 'held.txt'
[IO.File]::WriteAllText($locked, "hello`n")
$hold = [IO.File]::Open($locked, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
Check 'a held file is not ready' (-not (Wait-FileReady $locked -timeoutMs 120))
$threw = $false
try { [void](Read-AllBytes $locked -timeoutMs 120) } catch { $threw = $true }
Check 'reading a held file gives up cleanly' $threw
$hold.Close(); $hold.Dispose()
Check 'a released file is ready' (Wait-FileReady $locked -timeoutMs 1000)
Check 'and reads back' (([Text.Encoding]::UTF8.GetString((Read-AllBytes $locked))) -eq "hello`n")

# ---------------------------------------------------------------- fake host
function Get-FakePath([string]$spec) {
    $mem = ''
    if ($spec -match '^(.+)\((.+)\)$') { $ds = $Matches[1]; $mem = $Matches[2] } else { $ds = $spec }
    if ($mem) { return (Join-Path (Join-Path $fake $ds) $mem) }
    return (Join-Path $fake $ds)
}
function Get-FakeAttrs([string]$ds) {
    $f = Join-Path $fake ($ds + '.attrs')
    if (Test-Path $f) { return (Get-Content $f -Raw).Trim() }
    return 'FB 80 800 PS'
}

# stubs for everything that would talk to the emulator
function Invoke-Action([string]$action) { return @() }
function Get-Screen { return '' }
function Wait-Pattern([string]$p, [int]$t = 1000) { return $true }
function Start-Logon { }
function Stop-Logon { }
function Require-Password { }
function Enter-Ready { }
function Test-HttpConsole { return $false }
function Invoke-TsoCommand([string]$command) {
    if ($command -match "^LISTC LEVEL\('(.+)'\)") {
        # like TSO: LEVEL lists what is strictly BELOW the level, never the level itself
        $lvl = $Matches[1]
        $lines = @()
        foreach ($item in (Get-ChildItem -Path $fake | Where-Object { $_.Name -notlike '*.attrs' })) {
            if ($item.Name.StartsWith($lvl + '.')) {
                $lines += (' NONVSAM ---------------------------------------- ' + $item.Name)
            }
        }
        return ($lines -join "`n")
    }
    if ($command -match "^LISTDS '(.+)' MEMBERS") {
        $ds = $Matches[1]
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine(" $ds")
        [void]$sb.AppendLine(' --RECFM-LRECL-BLKSIZE-DSORG')
        [void]$sb.AppendLine('   ' + (Get-FakeAttrs $ds))
        [void]$sb.AppendLine(' --VOLUMES--')
        [void]$sb.AppendLine('   PUB003')
        $dir = Join-Path $fake $ds
        if (Test-Path $dir) {
            [void]$sb.AppendLine(' --MEMBERS--')
            foreach ($m in (Get-ChildItem -Path $dir -File)) { [void]$sb.AppendLine('   ' + $m.Name) }
        }
        return $sb.ToString()
    }
    if ($command -match "^RENAME '(.+)\((.+)\)' '(.+)\((.+)\)'") {
        $src = Join-Path (Join-Path $fake $Matches[1]) $Matches[2]
        $dst = Join-Path (Join-Path $fake $Matches[3]) $Matches[4]
        if (Test-Path $dst) { return "MEMBER $($Matches[4]) ALREADY EXISTS" }
        if (-not (Test-Path $src)) { return "MEMBER $($Matches[2]) NOT FOUND" }
        Move-Item -Force $src $dst
        return "MEMBER $($Matches[2]) RENAMED"
    }
    if ($command -match "^DELETE '(.+)\((.+)\)'") {
        Remove-Item -Force (Join-Path (Join-Path $fake $Matches[1]) $Matches[2]) -ErrorAction SilentlyContinue
        return "MEMBER $($Matches[2]) DELETED"
    }
    return ''
}
function Transfer-Get([string]$spec, [string]$local) {
    $p = Get-FakePath $spec
    if (-not (Test-Path $p)) { throw "no such member: $spec" }
    Copy-Item -Force $p $local
}
function Transfer-Put([string]$spec, [string]$local) {
    $p = Get-FakePath $spec
    $dir = Split-Path $p -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $ds = ($p.Substring($fake.Length + 1) -split '[\\/]')[0]
    if ([IO.Path]::GetFileName($p) -ne $ds) {
        $attrs = Join-Path $fake ($ds + '.attrs')
        if (Test-Path $attrs) { }
        else { Set-Content -Path $attrs -Value 'FB 80 800 PO' }
    }
    Copy-Item -Force $local $p
}

# ---------------------------------------------------------------- fixtures
function New-FakePds([string]$ds, [string[]]$members) {
    Set-Content -Path (Join-Path $fake ($ds + '.attrs')) -Value 'FB 80 800 PO'
    $dir = Join-Path $fake $ds
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    foreach ($m in $members) { Set-Content -Path (Join-Path $dir $m) -Value ("//" + $m + " JOB") }
}
New-FakePds 'HERC01.PRACTICE.JCL' @('FIRST', 'LIST')
New-FakePds 'HERC01.TEST.COBOL' @('MAIN')
Set-Content -Path (Join-Path $fake 'HERC01.LOG') -Value "one`ntwo"
Set-Content -Path (Join-Path $fake 'HERC01.LOG.attrs') -Value 'FB 80 800 PS'
Set-Content -Path (Join-Path $fake 'HERC01.BIN.attrs') -Value 'U 0 0 PO'
New-Item -ItemType Directory -Path (Join-Path $fake 'HERC01.BIN') -Force | Out-Null
Set-Content -Path (Join-Path $fake 'HERC01.BIN\LOAD1') -Value 'BIN'
# RECFM=FB but binary content: must be skipped
Set-Content -Path (Join-Path $fake 'HERC01.PROF.attrs') -Value 'FB 80 800 PO'
New-Item -ItemType Directory -Path (Join-Path $fake 'HERC01.PROF') -Force | Out-Null
[IO.File]::WriteAllBytes((Join-Path $fake 'HERC01.PROF\BINMEM'), [byte[]](0x49,0x53,0x50,0x00,0x00,0x37,0x00))
Set-Content -Path (Join-Path $fake 'HERC01.PROF\TEXTMEM') -Value '//TEXT JOB'

Set-Location $proj
$script:Json = $false

Write-Output '== export'
Invoke-Export 'HERC01.*' '' '' '' $false $false
Check 'PDS became a folder'    (Test-Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL'))
Check 'members became files'   ((Test-Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST')) -and
                                (Test-Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/LIST')))
Check 'SEQ became a file'      (Test-Path (Join-Path $proj 'mvs/HERC01.LOG'))
Check 'RECFM=U skipped'        (-not (Test-Path (Join-Path $proj 'mvs/HERC01.BIN')))
Check 'binary member skipped'  (-not (Test-Path (Join-Path $proj 'mvs/HERC01.PROF/BINMEM')))
Check 'text member kept'       (Test-Path (Join-Path $proj 'mvs/HERC01.PROF/TEXTMEM'))
Check 'manifest exists'        (Test-Path (Join-Path $proj 'mvs/.mvs-mirror.json'))

$manifest = Get-Content (Join-Path $proj 'mvs/.mvs-mirror.json') -Raw
Check 'manifest lists the forgotten list' ($manifest -match '"ignored"')
$files = ([regex]::Matches($manifest, '"member": ')).Count
Check ("manifest has 5 file records (got $files)") ($files -eq 5)

Write-Output '== an exact dataset name (no mask)'
Remove-Item -Recurse -Force (Join-Path $proj 'mvs') -ErrorAction SilentlyContinue
Invoke-Export 'HERC01.PRACTICE.JCL' '' '' '' $false $false | Out-Null
Check 'exact name exports'               (Test-Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST'))
$outList = (Invoke-Export 'HERC01.PRACTICE.JCL' '' '' '' $false $true) -join "`n"
Check 'exact name lists'                 ($outList -match 'HERC01.PRACTICE.JCL')
$names = @(Get-DatasetNames (Invoke-TsoCommand "LISTC LEVEL('HERC01.PRACTICE.JCL')"))
Check 'LEVEL does not return the level itself' (-not ($names -contains 'HERC01.PRACTICE.JCL'))

Write-Output '== a partial export keeps the rest of the manifest'
New-FakePds 'HERC01.PARTIAL.JCL' @('A', 'B')
Invoke-Export 'HERC01.PARTIAL.JCL' '' '' '' $true $false | Out-Null
Invoke-Export 'HERC01.PARTIAL.JCL' 'HERC01.PARTIAL.JCL/A' '' '' $false $false | Out-Null
$man = Get-Content -Raw (Join-Path $proj 'mvs/.mvs-mirror.json')
Check 'the other member survives a --select export' ($man -match 'HERC01.PARTIAL.JCL/B')
Check 'the selected member is tracked'              ($man -match 'HERC01.PARTIAL.JCL/A')

Write-Output '== export --select (member ids only, as the plugin sends them)'
Remove-Item -Recurse -Force (Join-Path $proj 'mvs')
Invoke-Export 'HERC01.*' 'HERC01.PRACTICE.JCL/LIST,HERC01.TEST.COBOL/MAIN' '' '' $false $false
Check 'selected members downloaded' ((Test-Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/LIST')) -and
                                     (Test-Path (Join-Path $proj 'mvs/HERC01.TEST.COBOL/MAIN')))
Check 'unselected member skipped'   (-not (Test-Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST')))
Check 'selected dataset is in the manifest' ((Get-Content (Join-Path $proj 'mvs/.mvs-mirror.json') -Raw) -match '"name": "HERC01.PRACTICE.JCL"')
# back to the full mirror for the checks below
Invoke-Export 'HERC01.*' '' '' '' $false $false

Write-Output '== status'
$st = Read-MirrorManifest
Check 'nothing dirty after export' ($st.Files.Count -eq 7)
Add-Content -Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') -Value '// CHANGED'
Set-Content -Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/NEW') -Value '// NEW'
Remove-Item (Join-Path $proj 'mvs/HERC01.LOG')
$out = (Invoke-MirrorStatus $false) -join "`n"
Check 'modified detected'  ($out -match 'modified\s+HERC01.PRACTICE.JCL/FIRST')
Check 'new detected'       ($out -match 'new\s+HERC01.PRACTICE.JCL/NEW')
Check 'missing detected'   ($out -match 'missing\s+HERC01.LOG')

$jsonText = ''
$script:Json = $true
$jsonText = (Invoke-MirrorStatus $false) -join "`n"
$script:Json = $false
Check 'status --json carries the file list' ($jsonText -match '"files":\[' -and $jsonText -match '"id":"HERC01.PRACTICE.JCL/FIRST"')

Write-Output '== sync (two-phase)'
Invoke-MirrorSync '' '' $false $false
Check 'modified member reached the host' ((Get-Content (Join-Path $fake 'HERC01.PRACTICE.JCL/FIRST') -Raw) -match 'CHANGED')
Check 'new member created'     (Test-Path (Join-Path $fake 'HERC01.PRACTICE.JCL/NEW'))
$left = Get-ChildItem -Path (Join-Path $fake 'HERC01.PRACTICE.JCL') -File |
        Where-Object { $_.Name -match '^[MB][0-9A-F]{6}$' }
Check 'no temp member left'    ($null -eq $left)

Write-Output '== conflict guard'
Add-Content -Path (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') -Value '// LOCAL'
Set-Content -Path (Join-Path $fake 'HERC01.PRACTICE.JCL/FIRST') -Value '// REMOTE'
$code = 0
try { Invoke-MirrorPut (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') $false $false }
catch {
    if ($_.Exception.Data.Contains('mvsCode')) { $code = [int]$_.Exception.Data['mvsCode'] } else { $code = 99 }
}
Check 'conflict raises code 6' ($code -eq 6)
Check 'local copy untouched'   ((Get-Content (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') -Raw) -match 'LOCAL')
Check 'host untouched'         ((Get-Content (Join-Path $fake 'HERC01.PRACTICE.JCL/FIRST') -Raw) -match 'REMOTE')
$r = Invoke-MirrorPut (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') $true $false
Check '--force pushes anyway'  ((Get-Content (Join-Path $fake 'HERC01.PRACTICE.JCL/FIRST') -Raw) -match 'LOCAL')

Write-Output '== which'
$w = Invoke-Which (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') 6>$null
$w = (Resolve-MirrorPath (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST'))
Check 'which resolves a member' ($w.Id -eq 'HERC01.PRACTICE.JCL/FIRST' -and $w.Tracked)
$n = (Resolve-MirrorPath (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/BRANDNEW'))
Check 'which marks unknown members as new' ($n.Id -eq 'HERC01.PRACTICE.JCL/BRANDNEW' -and -not $n.Tracked)
$o = (Resolve-MirrorPath (Join-Path $proj 'outside.txt'))
Check 'which rejects paths outside the mirror' ($null -ne $o.Error)

Write-Output '== forget'
Remove-Item (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/BRANDNEW') -ErrorAction SilentlyContinue
Invoke-MirrorForget @('HERC01.TEST.COBOL') $false $true $false
Check 'folder removed'          (-not (Test-Path (Join-Path $proj 'mvs/HERC01.TEST.COBOL')))
$m2 = Get-Content (Join-Path $proj 'mvs/.mvs-mirror.json') -Raw
Check 'recorded as ignored'     ($m2 -match '"ignored": "HERC01.TEST.COBOL"')
$before = (Get-ChildItem (Join-Path $fake 'HERC01.TEST.COBOL') -File).Count
Invoke-Export 'HERC01.*' '' '' '' $false $false
Check 'export does not bring it back' (-not (Test-Path (Join-Path $proj 'mvs/HERC01.TEST.COBOL')))
Check 'host copy untouched'     ((Get-ChildItem (Join-Path $fake 'HERC01.TEST.COBOL') -File).Count -eq $before)
Check 'ignored list survives export' ((Get-Content (Join-Path $proj 'mvs/.mvs-mirror.json') -Raw) -match '"ignored": "HERC01.TEST.COBOL"')

Write-Output '== adopt a directory: new PDS mirrored empty, then filled locally'
New-FakePds 'HERC01.CLONE.JCL' @()
Invoke-Export 'HERC01.CLONE.JCL' '' '' '' $false $false | Out-Null
Check 'empty PDS becomes a tracked folder' (Test-Path (Join-Path $proj 'mvs/HERC01.CLONE.JCL'))
Check 'dataset recorded in the manifest'   ((Get-Content (Join-Path $proj 'mvs/.mvs-mirror.json') -Raw) -match '"name": "HERC01.CLONE.JCL"')
Copy-Item (Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST') (Join-Path $proj 'mvs/HERC01.CLONE.JCL/COPIED1')
$stClone = (Invoke-MirrorStatus $false) -join "`n"
Check 'copied member shows as new' ($stClone -match 'new\s+HERC01.CLONE.JCL/COPIED1')
Invoke-MirrorSync '' '' $false $false | Out-Null
Check 'sync pushed the copied member' (Test-Path (Join-Path $fake 'HERC01.CLONE.JCL/COPIED1'))

Write-Output '== CRLF in the local file (what a Windows emulator/editor produces)'
# s3270.exe on Windows may hand us CRLF line endings, and an editor may write them back.
# The manifest hash is the LF-normalised content, so neither may look like a change.
function Transfer-Get([string]$spec, [string]$local) {
    $p = Get-FakePath $spec
    if (-not (Test-Path $p)) { throw "no such member: $spec" }
    $text = ([IO.File]::ReadAllText($p)) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($local, ($text -replace "`n", "`r`n"))
}
function Transfer-Put([string]$spec, [string]$local) {
    $p = Get-FakePath $spec
    $dir = Split-Path $p -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $text = ([IO.File]::ReadAllText($local)) -replace "`r`n", "`n"
    [IO.File]::WriteAllText($p, $text)
}

Remove-Item -Recurse -Force (Join-Path $proj 'mvs')
Invoke-Export 'HERC01.PRACTICE.*' '' '' '' $false $false | Out-Null
$crlfFile = Join-Path $proj 'mvs/HERC01.PRACTICE.JCL/FIRST'
Check 'downloaded file has CRLF'   (([IO.File]::ReadAllText($crlfFile)).Contains("`r"))
$st2 = (Invoke-MirrorStatus $false) -join "`n"
Check 'CRLF is not a modification' ($st2 -match '0 modified')
Add-Content -Path $crlfFile -Value '// EDITED ON WINDOWS'
$r2 = $null
try { $r2 = Send-FileGuarded 'HERC01.PRACTICE.JCL(FIRST)' $crlfFile (Find-ManifestFile 'HERC01.PRACTICE.JCL/FIRST').Sha $false $true }
catch { Write-Output ('  (put failed: ' + $_.Exception.Message + ')') }
Check 'put verifies a CRLF local file' ($null -ne $r2)
Check 'host copy keeps the edit' (([IO.File]::ReadAllText((Join-Path $fake 'HERC01.PRACTICE.JCL/FIRST'))).Contains('EDITED ON WINDOWS'))

# ------------------------------------- a project with nothing mirrored yet (only .mvs3270)
# This is the class of bug that hit the panels: an unset flag reaching a [bool] parameter
# ("Cannot convert value "" to type System.Boolean"), and "no manifest" being an error.
$fresh = Join-Path $work 'fresh'
New-Item -ItemType Directory -Path $fresh -Force | Out-Null
Set-Content -Path (Join-Path $fresh '.mvs3270') -Value @('user = HERC01', 'pass = x')
$exe = (Get-Process -Id $PID).Path
$cliPS = Join-Path $here 'bin/mvs.ps1'
$errFile = Join-Path $work 'fresh.err'
Push-Location $fresh
foreach ($cmd in @(@('stage'), @('status'), @('backup', '--plan'))) {
    $null = & $exe -NoProfile -File $cliPS @cmd 2> $errFile
    $rc = $LASTEXITCODE
    $label = ($cmd -join ' ')
    $errText = ''
    if (Test-Path $errFile) { $errText = ((Get-Content $errFile -Raw) -as [string]) }
    Check ("mvs.ps1 " + $label + " exits 0") ($rc -eq 0)
    Check ("mvs.ps1 " + $label + " says nothing on stderr") ([string]::IsNullOrWhiteSpace($errText))
}
$json = & $exe -NoProfile -File $cliPS --json stage 2> $errFile
$rcJson = $LASTEXITCODE
Pop-Location
Check 'mvs.ps1 --json stage is valid JSON' ($rcJson -eq 0 -and ($null -ne (ConvertFrom-Json ($json -join "`n"))))
$manifest = Join-Path (Join-Path $fresh 'mvs') '.mvs-mirror.json'
Check 'an empty manifest was created' (Test-Path $manifest)
$parsed = $null
try { $parsed = ConvertFrom-Json (Get-Content $manifest -Raw) } catch { }
Check 'with every section in it' ($null -ne $parsed -and $null -ne $parsed.backups -and $null -ne $parsed.backup_plan -and $parsed.files.Count -eq 0)

# the plan has to survive a save + reopen (records starting with {"id" are easy to misread)
Push-Location $fresh
$null = & $exe -NoProfile -File $cliPS --json backup --plan --save --include 'HERC01.PLAN.JCL@HERC01.PLAN.JCL.X1' 2>&1
$after = & $exe -NoProfile -File $cliPS --json backup --plan 2>&1
Pop-Location
$afterObj = $null
try { $afterObj = ConvertFrom-Json ($after -join "`n") } catch { }
Check 'a saved plan comes back after reopening' ($null -ne $afterObj -and @($afterObj.rows).Count -eq 1 -and $afterObj.rows[0].id -eq 'HERC01.PLAN.JCL')
Check 'an empty suffix falls back to the default pattern' ($null -ne $afterObj -and $afterObj.suffix -match '^D[0-9]{6}$')

# ------------------------------------------------------------- forget cannot escape the mirror
Check 'an id with a member is accepted' (Test-MirrorId 'HERC01.JCL/A')
Check 'a ../ id is not an id' (-not (Test-MirrorId '../VICTIM'))
Check 'an absolute path is not an id' (-not (Test-MirrorId '/tmp/X'))
Check 'a rooted Windows path is not an id' (-not (Test-MirrorId 'C:/X'))
Check 'a normal id stays inside the mirror' (Test-InsideMirror 'HERC01.PRACTICE.JCL/FIRST')
Check 'a rooted path does not' (-not (Test-InsideMirror ([IO.Path]::Combine($work, 'ESCAPE'))))

# end to end: a file one level above the mirror must survive `forget ../VICTIM`
$outer = Join-Path $work 'VICTIM'
Set-Content -Path $outer -Value 'secret'
$exe = (Get-Process -Id $PID).Path
$cli = Join-Path $here 'bin/mvs.ps1'
Push-Location $proj
$outTrav = & $exe -NoProfile -File $cli forget '../VICTIM' --to (Join-Path $proj 'mvs') 2>&1
$rcTrav = $LASTEXITCODE
Pop-Location
Check 'a ../ path makes the CLI fail' ($rcTrav -ne 0)
Check 'the file above the mirror survives' (Test-Path $outer)

Push-Location $proj
$abs = Join-Path $work 'ABS.VICTIM'; Set-Content -Path $abs -Value 'secret'
$null = & $exe -NoProfile -File $cli forget $abs --to (Join-Path $proj 'mvs') 2>&1
$rcAbs = $LASTEXITCODE
Pop-Location
Check 'an absolute path makes the CLI fail' ($rcAbs -ne 0)
Check 'that file survives too' (Test-Path $abs)

# ------------------------------------------------- a member that takes the connection down
# The host drops the TLS session mid-transfer; s3270 is dead, so every later Transfer would say
# just "error". That member is skipped, the session is re-established, the rest still arrives.
$dropDs = 'HERC01.DROP.JCL'
New-Item -ItemType Directory -Path (Join-Path $fake $dropDs) -Force | Out-Null
Set-Content -Path (Join-Path $fake ($dropDs + '.attrs')) -Value 'FB 80 800 PO'
foreach ($mem in @('D1', 'D2', 'D3')) { Set-Content -Path (Join-Path $fake "$dropDs/$mem") -Value ('//' + $mem + ' JOB') }
$script:restarts = 0
function Restart-Session-Safe { $script:restarts++; return $true }
function Transfer-Get([string]$spec, [string]$local) {
    if ($spec -eq ($dropDs + '(D2)')) { throw 'tls: recv: error 10054 (an existing connection was forcibly closed by the remote host) disconnected' }
    $p = Get-FakePath $spec
    if (-not (Test-Path $p)) { throw "no such member: $spec" }
    Copy-Item -Force $p $local
}
$script:S.NoExit = $true
$out = (Invoke-Export $dropDs '' '' '' $true $false) -join "`n"
$dropSkip = (Read-MirrorManifest).Skipped | Where-Object { $_.Id -eq ($dropDs + '/D2') } | Select-Object -First 1
Check 'the dropped member is skipped' ($null -ne $dropSkip -and $dropSkip.Reason -match 'dropped the connection')
Check 'the session was re-established' ($script:restarts -eq 1)
Check 'the others still arrived' ((Test-Path (Join-Path $proj "mvs/$dropDs/D1")) -and (Test-Path (Join-Path $proj "mvs/$dropDs/D3")))

Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("{0} passed, {1} failed" -f $script:count, $script:failed)
if ($script:failed -gt 0) { exit 1 }
