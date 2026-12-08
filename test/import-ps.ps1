# Offline test for the PowerShell import engine (lib/mvs3270-import.ps1).
# A directory tree plays MVS; the host-facing functions are stubs. No 3270, no credentials.
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
. (Join-Path $here 'lib/mvs3270-core.ps1')
. (Join-Path $here 'lib/mvs3270-mirror.ps1')
. (Join-Path $here 'lib/mvs3270-import.ps1')

$testDir = Join-Path ([IO.Path]::GetTempPath()) ('mvsimp-' + [Guid]::NewGuid().ToString('N'))
$fake = Join-Path $testDir 'host'
$proj = Join-Path $testDir 'proj'
New-Item -ItemType Directory -Path $fake, $proj -Force | Out-Null
$script:S.CacheDir = Join-Path $testDir 'cache'
New-Item -ItemType Directory -Path $script:S.CacheDir -Force | Out-Null
Set-Location $proj
$script:Json = $false

$script:passed = 0; $script:failed = 0
function Check([string]$label, [bool]$ok) {
    if ($ok) { $script:passed++; Write-Output ("  ok   " + $label) }
    else { $script:failed++; Write-Output ("  FAIL " + $label) }
}

function Get-FakePath([string]$spec) {
    $mem = ''
    if ($spec -match '^(.+)\((.+)\)$') { return (Join-Path (Join-Path $fake $Matches[1]) $Matches[2]) }
    return (Join-Path $fake $spec)
}
function Get-FakeAttrs([string]$ds) {
    $f = Join-Path $fake ($ds + '.attrs')
    if (Test-Path $f) { return (Get-Content $f -Raw).Trim() }
    return 'FB 80 8000 PS'
}
function New-FakePds([string]$ds, [string[]]$members) {
    Set-Content -Path (Join-Path $fake ($ds + '.attrs')) -Value 'FB 80 3120 PO'
    $dir = Join-Path $fake $ds
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    foreach ($m in $members) { Set-Content -Path (Join-Path $dir $m) -Value ('//' + $m + ' JOB') }
}

# ---------------------------------------------------------------- stubs
function Invoke-Action([string]$a) { return @() }
function Get-Screen { return '' }
function Wait-Pattern([string]$p, [int]$t = 1000) { return $true }
$script:Logins = 0
function Start-Logon { $script:Logins++ }
function Stop-Logon { }
function Require-Password { }
function Enter-Ready { }
function Test-HttpConsole { return $false }

function Invoke-TsoCommand([string]$command) {
    if ($command -match "^LISTC LEVEL\('(.+)'\)") {
        $lines = @()
        foreach ($item in (Get-ChildItem -Path $fake | Where-Object { $_.Name -notlike '*.attrs' })) {
            $lines += (' NONVSAM ---------------------------------------- ' + $item.Name)
        }
        return ($lines -join "`n")
    }
    if ($command -match "^LISTDS '(.+)' MEMBERS") {
        $ds = $Matches[1]
        if (-not (Test-Path (Join-Path $fake $ds)) -and -not (Test-Path (Join-Path $fake ($ds + '.attrs')))) {
            return "IKJ56707I DATA SET $ds NOT FOUND"
        }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine(" $ds")
        [void]$sb.AppendLine(' --RECFM-LRECL-BLKSIZE-DSORG')
        [void]$sb.AppendLine('   ' + (Get-FakeAttrs $ds))
        [void]$sb.AppendLine(' --VOLUMES--'); [void]$sb.AppendLine('   PUB003')
        $dir = Join-Path $fake $ds
        if (Test-Path $dir) {
            [void]$sb.AppendLine(' --MEMBERS--')
            foreach ($m in (Get-ChildItem $dir -File)) { [void]$sb.AppendLine('   ' + $m.Name) }
        }
        return $sb.ToString()
    }
    if ($command -match "^LISTDS '(.+)'") {
        $ds = $Matches[1]
        if (-not (Test-Path (Join-Path $fake $ds)) -and -not (Test-Path (Join-Path $fake ($ds + '.attrs')))) {
            return "IKJ56707I DATA SET $ds NOT FOUND"
        }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine(" $ds")
        [void]$sb.AppendLine(' --RECFM-LRECL-BLKSIZE-DSORG')
        [void]$sb.AppendLine('   ' + (Get-FakeAttrs $ds))
        [void]$sb.AppendLine(' --VOLUMES--'); [void]$sb.AppendLine('   PUB003')
        return $sb.ToString()
    }
    if ($command -match "^RENAME '(.+)\((.+)\)' '(.+)\((.+)\)'") {
        $src = Join-Path (Join-Path $fake $Matches[1]) $Matches[2]
        $dst = Join-Path (Join-Path $fake $Matches[3]) $Matches[4]
        if (Test-Path $dst) { return 'ALREADY EXISTS' }
        Move-Item -Force $src $dst; return 'RENAMED'
    }
    if ($command -match "^DELETE '(.+)\((.+)\)'") {
        Remove-Item -Force (Join-Path (Join-Path $fake $Matches[1]) $Matches[2]) -ErrorAction SilentlyContinue
        return 'DELETED'
    }
    if ($command -match "^DELETE '(.+)'") {
        Remove-Item -Recurse -Force (Join-Path $fake $Matches[1]) -ErrorAction SilentlyContinue
        Remove-Item -Force (Join-Path $fake ($Matches[1] + '.attrs')) -ErrorAction SilentlyContinue
        return 'DELETED'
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
    Copy-Item -Force $local $p
}
# the allocator needs the console/JCL machinery: for this test it simply creates the dataset
function New-MvsDataset([string]$ds, [string]$recfm = 'FB', [string]$lrecl = '80',
                        [string]$blksize = '800', [string]$space = '1,1',
                        [string]$dir = '10', [bool]$sequential = $false) {
    Write-Output ("  (alloc {0} {1} {2} {3})" -f $ds, $recfm, $lrecl, $blksize) | Out-Null
    Add-Content -Path (Join-Path $testDir 'alloc.log') -Value ("$ds $recfm $lrecl $blksize $dir $sequential")
    if ($sequential) {
        Set-Content -Path (Join-Path $fake $ds) -Value ''
        Set-Content -Path (Join-Path $fake ($ds + '.attrs')) -Value ("{0} {1} {2} PS" -f $recfm, $lrecl, $blksize)
    } else {
        New-FakePds $ds @()
        Set-Content -Path (Join-Path $fake ($ds + '.attrs')) -Value ("{0} {1} {2} PO" -f $recfm, $lrecl, $blksize)
    }
    return $true
}

# ---------------------------------------------------------------- fixtures
New-FakePds 'HERC01.EXIST.JCL' @('OLD')
Set-Content -Path (Join-Path $fake 'HERC01.EXIST.JCL/OLD') -Value '//OLD JOB'
$root = Join-Path $proj 'mvs'
New-Item -ItemType Directory -Path (Join-Path $root 'HERC01.EXIST.JCL') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'HERC01.NEW.JCL') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'HERC01.NEW.COBOL') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'install') -Force | Out-Null
Set-Content -Path (Join-Path $root 'HERC01.NEW.JCL/HELLO') -Value '//HELLO JOB'
Set-Content -Path (Join-Path $root 'HERC01.NEW.JCL/TWO')   -Value '//TWO JOB'
Set-Content -Path (Join-Path $root 'HERC01.NEW.COBOL/MAIN') -Value '       IDENTIFICATION DIVISION.'
Set-Content -Path (Join-Path $root 'HERC01.EXIST.JCL/NEWMEM') -Value '//NEW MEMBER'
Set-Content -Path (Join-Path $root 'HERC01.EXIST.JCL/OLD') -Value '//OLD JOB REPLACED'
Set-Content -Path (Join-Path $root 'install/hello.jcl') -Value 'hello'
Set-Content -Path (Join-Path $root 'notes.txt') -Value 'not for mvs'
Set-Content -Path (Join-Path $root 'HERC01.LOAD.CNTL') -Value '//SEQ'

Write-Output '== stage: the plan'
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'new PDS member is to upload'      ($out -match '\[x\] HERC01.NEW.JCL/HELLO')
Check 'existing dataset marked exists'   ($out -match 'HERC01.EXIST.JCL/NEWMEM\s.*exists')
Check 'new dataset to be created'        ($out -match 'HERC01.NEW.JCL/HELLO\s.*create FB 80 3120')
Check 'COBOL DCB default'                ($out -match 'HERC01.NEW.COBOL/MAIN\s.*create FB 80 27920')
Check 'sequential dataset planned'       ($out -match '\[x\] HERC01.LOAD.CNTL\s.*FB 80 8000')
Check 'invalid member unmapped+suggest'  ($out -match 'install/hello.jcl.*unmapped.*suggested: HELLO')
Check 'invalid root file unmapped'       ($out -match 'notes.txt.*unmapped')
if (-not ($out -match '6 to upload \(3 dataset\(s\) to create\), 0 held, 0 synced, 2 blocked')) {
    Write-Output ('    summary was: ' + (($out -split "`n" | Where-Object { $_ -match 'to upload' }) -join ''))
}
if ($env:IMPDEBUG) { ($out -split "`n") | ForEach-Object { Write-Output ("    | " + $_) } }
Check 'summary counts'                   ($out -match '6 to upload \(3 dataset\(s\) to create\), 0 held, 0 synced, 2 blocked')

Write-Output '== .mvs-hold / .mvs-map'
Set-Content -Path (Join-Path $root '.mvs-hold') -Value "HERC01.NEW.COBOL`nHERC01.NEW.JCL/TWO"
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'held member shows [ ]'            ($out -match '\[ \] HERC01.NEW.JCL/TWO')
Check 'held dataset parks its members'   ($out -match '\[ \] HERC01.NEW.COBOL/MAIN')
Remove-Item -Force (Join-Path $root '.mvs-hold')
Set-Content -Path (Join-Path $root '.mvs-map') -Value "install/hello.jcl = HERC01.INST.JCL(HELLO)`ndcb HERC01.INST.JCL = FB 80 3120 DIR 20 TRACKS(10,10)"
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'mapped row is uploadable'         ($out -match '\[x\] install/hello.jcl\s+HERC01.INST.JCL\(HELLO\)')
Check 'mapped DCB is used'               ($out -match 'create FB 80 3120 DIR 20 TRACKS\(10,10\)')
Remove-Item -Force (Join-Path $root '.mvs-map')

Write-Output '== collisions'
Set-Content -Path (Join-Path $root '.mvs-map') -Value 'install/hello.jcl = HERC01.NEW.JCL(HELLO)'
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'both rows are collisions'         (($out -match '\[?\] HERC01.NEW.JCL/HELLO.*collision') -and ($out -match '\[?\] install/hello.jcl.*collision'))
Remove-Item -Force (Join-Path $root '.mvs-map')

Write-Output '== stage reads the folder alone'
$script:Logins = 0
$alone = (Invoke-Stage '' '' '' $false) -join "`n"
Check 'stage without --check opens no session' ($script:Logins -eq 0)
Check 'and says the host was not checked' ($alone -match 'host not checked')
Check 'unknown host facts read as host?' ($alone -match 'host\?')

Write-Output '== upload'
Remove-Item -Force (Join-Path $testDir 'alloc.log') -ErrorAction SilentlyContinue
$out = (Invoke-Upload '' '' '' $false $false) -join "`n"
Check 'upload reports success'           ($out -match 'failed 0, datasets created 3')
Check 'created the JCL library'          ((Get-Content -Raw (Join-Path $testDir 'alloc.log')) -match 'HERC01.NEW.JCL FB 80 3120')
Check 'created the COBOL library'        ((Get-Content -Raw (Join-Path $testDir 'alloc.log')) -match 'HERC01.NEW.COBOL FB 80 27920')
Check 'created the sequential dataset'   ((Get-Content -Raw (Join-Path $testDir 'alloc.log')) -match 'HERC01.LOAD.CNTL FB 80 8000')
Check 'did not allocate the existing one' (-not ((Get-Content -Raw (Join-Path $testDir 'alloc.log')) -match 'HERC01.EXIST.JCL'))
Check 'member landed in the new PDS'     (Test-Path (Join-Path $fake 'HERC01.NEW.JCL/HELLO'))
Check 'member landed in the existing PDS' (Test-Path (Join-Path $fake 'HERC01.EXIST.JCL/NEWMEM'))
Check 'existing member overwritten'      ((Get-Content (Join-Path $fake 'HERC01.EXIST.JCL/OLD') -Raw) -match 'REPLACED')
Check 'backup of the replaced member'    ((Get-ChildItem -Recurse (Join-Path $script:S.CacheDir 'backups') -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0)
Check 'sequential dataset landed'        (Test-Path (Join-Path $fake 'HERC01.LOAD.CNTL'))
Check 'unmapped files not uploaded'      ((-not (Test-Path (Join-Path $fake 'notes.txt'))) -and (-not (Test-Path (Join-Path $fake 'install'))))
Check 'manifest records the uploads'     ((Get-Content (Join-Path $root '.mvs-mirror.json') -Raw) -match 'HERC01.NEW.JCL/HELLO')
Check 'manifest has the created dataset' ((Get-Content (Join-Path $root '.mvs-mirror.json') -Raw) -match '"name": "HERC01.NEW.JCL"')

Write-Output '== re-run uploads nothing'
$out = (Invoke-Upload '' '' '' $false $false) -join "`n"
Check 'second upload finds nothing'      ($out -match 'nothing to upload')
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'everything is synced now'         ($out -match '0 to upload .*6 synced')

Write-Output '== an edited file shows as modified'
Set-Content -Path (Join-Path $root 'HERC01.NEW.JCL/HELLO') -Value '//HELLO JOB EDITED'
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'modified row is marked'           ($out -match '\[x\] HERC01.NEW.JCL/HELLO.*modified')

Write-Output '== a dataset deleted on the host makes its files uploadable again'
Remove-Item -Recurse -Force (Join-Path $fake 'HERC01.LOAD.CNTL')
Remove-Item -Force (Join-Path $fake 'HERC01.LOAD.CNTL.attrs')
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'dataset gone -> upload again'     ($out -match '\[x\] HERC01.LOAD.CNTL.*create')

Write-Output '== a forgotten dataset is not uploadable'
Invoke-MirrorForget @('HERC01.NEW.COBOL') $false $true $false | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'HERC01.NEW.COBOL') -Force | Out-Null
Set-Content -Path (Join-Path $root 'HERC01.NEW.COBOL/MAIN') -Value '       IDENTIFICATION DIVISION.'
$out = (Invoke-Stage '' '' '' $true) -join "`n"
Check 'shows as ignored'                 ($out -match '\[ \] HERC01.NEW.COBOL/MAIN.*ignored')
$out = (Invoke-Upload '' '' '' $true $false) -join "`n"
Check 'not in the work list'             (-not ($out -match 'COBOL/MAIN'))

Write-Output '== a modified mirrored file keeps its conflict guard'
Invoke-Export 'HERC01.NEW.JCL' '' '' '' $true $false | Out-Null
Set-Content -Path (Join-Path $root 'HERC01.NEW.JCL/HELLO') -Value '// LOCAL CHANGE'
Set-Content -Path (Join-Path $fake 'HERC01.NEW.JCL/HELLO') -Value '// HOST CHANGED'
$code = 0
try { Invoke-Upload 'HERC01.NEW.JCL/HELLO' '' '' $false $false }
catch { if ($_.Exception.Data.Contains('mvsCode')) { $code = [int]$_.Exception.Data['mvsCode'] } else { $code = 1 } }
$hostNow = (Get-Content -Raw (Join-Path $fake 'HERC01.NEW.JCL/HELLO'))
Check 'conflict stops the upload'        ($hostNow -match 'HOST CHANGED')
Check 'exit code is 7 (partial)'         ($code -eq 7)
Invoke-Upload 'HERC01.NEW.JCL/HELLO' '' '' $false $true | Out-Null
Check '--force overrides the guard'      ((Get-Content -Raw (Join-Path $fake 'HERC01.NEW.JCL/HELLO')) -match 'LOCAL CHANGE')

Write-Output '== --dry-run changes nothing'
New-Item -ItemType Directory -Path (Join-Path $root 'HERC01.DRY.JCL') -Force | Out-Null
Set-Content -Path (Join-Path $root 'HERC01.DRY.JCL/ONE') -Value '//DRY'
$out = (Invoke-Upload '' '' '' $true $false) -join "`n"
Check 'dry run lists the work'           ($out -match 'would upload HERC01.DRY.JCL/ONE')
Check 'dry run created nothing'          (-not (Test-Path (Join-Path $fake 'HERC01.DRY.JCL')))

Remove-Item -Recurse -Force $testDir -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("{0} passed, {1} failed" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
