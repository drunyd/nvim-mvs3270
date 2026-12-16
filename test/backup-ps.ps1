# Offline test of `backup` (PowerShell): JCL shape, guards, the manifest record, the host scan.
param()
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
. (Join-Path $here 'lib/mvs3270-core.ps1')
. (Join-Path $here 'lib/mvs3270-mirror.ps1')
. (Join-Path $here 'lib/mvs3270-import.ps1')
. (Join-Path $here 'lib/mvs3270-backup.ps1')

$work = Join-Path ([IO.Path]::GetTempPath()) ('mvsbk-' + [Guid]::NewGuid().ToString('N'))
$proj = Join-Path $work 'proj'; New-Item -ItemType Directory -Path (Join-Path $proj 'mvs') -Force | Out-Null
$script:S.CacheDir = Join-Path $work 'cache'; New-Item -ItemType Directory -Path $script:S.CacheDir -Force | Out-Null
$script:S.User = 'HERC01'; $script:S.NoExit = $true; $script:S.Quiet = $true
$script:M.Root = (Join-Path $proj 'mvs')
$script:M.Manifest = Join-Path $script:M.Root '.mvs-mirror.json'

$pass = 0; $fail = 0
function Check([string]$label, [bool]$ok) {
    if ($ok) { $script:count++; Write-Output ("  ok   " + $label) }
    else { $script:failed++; Write-Output ("  FAIL " + $label) }
}
$script:count = 0; $script:failed = 0

# ---------------------------------------------------------------- fake host
$script:DsAttrs = @{
    'HERC01.LOADLIB'       = 'U 0 6144 PO'
    'HERC01.SEQ.DATA'      = 'FB 80 8000 PS'
    'HERC01.LOADLIB.D260101' = 'FB 80 3120 PO'
}
$script:DsMembers = @{ 'HERC01.LOADLIB' = @('MODA','MODB') }
$script:Vsam = @{
    'HERC01.VS.KSDS' = @{ Type = 'KSDS'; Keylen = 8; Avgl = 80; Maxl = 80; Rec = 5; Vol = 'TSO001' }
    'HERC01.VS.ESDS' = @{ Type = 'ESDS'; Keylen = 0; Avgl = 80; Maxl = 80; Rec = 12; Vol = 'TSO001' }
    'HERC01.VS.AIX'  = @{ Type = 'AIX' }
}
$script:Uploaded = ''
$script:Created = @{}

function Require-Password { }
function Start-Logon { }
function Vs_LISTING([string]$name) {
    $v = $script:Vsam[$name]
    if (-not $v) { return '' }
    if ($v.Type -eq 'AIX') { return (" AIX ----------- {0}`n      ASSOCIATIONS" -f $name) }
    $lines = @(
        (" CLUSTER ------- {0}" -f $name),
        '      ASSOCIATIONS',
        ("        DATA-----VSAMDSET.DATA.{0}" -f $name)
    )
    if ($v.Type -eq 'KSDS') { $lines += ("        INDEX----VSAMDSET.INDEX.{0}" -f $name) }
    $lines += ("    DATA ------- VSAMDSET.DATA.{0}" -f $name)
    $lines += '      ATTRIBUTES'
    $lines += ("        KEYLEN----------------{0}     AVGLRECL--------------{1}     BUFSPACE------5120" -f $v.Keylen, $v.Avgl)
    $lines += ("        RKP--------------------0     MAXLRECL--------------{0}     EXCPEXIT------(NULL)" -f $v.Maxl)
    switch ($v.Type) {
        'KSDS' { $lines += '        SHROPTNS(1,3)   RECOVERY     SUBALLOC         NOERASE     INDEXED' }
        'ESDS' { $lines += '        SHROPTNS(1,3)   RECOVERY     SUBALLOC         NOERASE     NONINDEXED' }
        'RRDS' { $lines += '        SHROPTNS(1,3)   RECOVERY     SUBALLOC         NOERASE     NUMBERED' }
    }
    $lines += '      STATISTICS'
    $lines += ("        REC-TOTAL--------------{0}     SPLITS-CI--------------0     EXCPS---------7" -f $v.Rec)
    $lines += '      VOLUME'
    $lines += ("        VOLSER------------{0}     PHYREC-SIZE---------4096" -f $v.Vol)
    return ($lines -join "`n")
}

function Invoke-TsoCommand([string]$cmd) {
    if ($cmd -match "^LISTCAT ENTRIES\('(.+)'\) NAME$") {
        $name = $Matches[1]
        if ($script:Vsam.ContainsKey($name)) {
            $t = $script:Vsam[$name].Type
            if ($t -eq 'AIX') { return (" AIX ----------- {0}`n      IN-CAT --- SYS1.UCAT" -f $name) }
            return (" CLUSTER ------- {0}`n      IN-CAT --- SYS1.UCAT" -f $name)
        }
        if ($script:DsAttrs.ContainsKey($name) -or $script:Created.ContainsKey($name)) {
            return (" NONVSAM ------- {0}`n      IN-CAT --- SYS1.UCAT" -f $name)
        }
        return (" ENTRY {0} NOT FOUND+`n ** {0} NOT LISTED" -f $name)
    }
    if ($cmd -match "^LISTCAT ENTRIES\('(.+)'\) ALL$") {
        return (Vs_LISTING $Matches[1])
    }
    if ($cmd -match "^LISTDS '(.+)' MEMBERS$") {
        $ds = $Matches[1]
        $m = $script:DsMembers[$ds]
        if (-not $m) { return '' }
        return (" SYSLIB -- RECFM-LRECL-BLKSIZE-DSORG`n  U 0 6144 PO`n`n MEMBERS FOR $ds`n   " + ($m -join "`n   "))
    }
    if ($cmd -match "^LISTDS '(.+)'$") {
        $ds = $Matches[1]
        $a = $script:DsAttrs[$ds]
        if (-not $a) { return "DATA SET $ds NOT FOUND" }
        return (" $ds --RECFM-LRECL-BLKSIZE-DSORG`n  $a")
    }
    if ($cmd -match "^LISTC LEVEL\('(.+)'\)$") {
        $ds = $Matches[1]
        if ($ds -eq 'HERC01.LOADLIB') {
            return " NONVSAM ------- HERC01.LOADLIB.D261208`n NONVSAM ------- HERC01.LOADLIB.D261201`n NONVSAM ------- HERC01.LOADLIB.SAVE.MODA"
        }
        return ''
    }
    if ($cmd -match "^SUBMIT '") {
        # the job "runs": the targets in the JCL become existing datasets
        foreach ($line in ($script:Uploaded -split "`n")) {
            if ($line -match 'DSN=([^,]+),DISP=\(NEW') { $script:CreatedTarget = $Matches[1] }
            if ($line -match 'DCB=([^,]+),') { $script:Created[$script:CreatedTarget] = $Matches[1] }
        }
        # VSAM: "DEFINE CLUSTER (NAME(x)" ... "MODEL(y)" defines x with y's attributes
        $defName = ''; $defModel = ''
        foreach ($line in ($script:Uploaded -split "`n")) {
            if ($line -match 'DEFINE CLUSTER \(NAME\(([^)]+)\)') { $defName = $Matches[1] }
            elseif ($line -match 'MODEL\(([^)]+)\)') { $defModel = $Matches[1] }
            if ($line -match '^/\*' -and $defName -and $defModel) {
                $script:Vsam[$defName] = $script:Vsam[$defModel].Clone()
                $defName = ''; $defModel = ''
            }
        }
        return ' IKJ56250I JOB HERC01A(JOB00042) SUBMITTED'
    }
    return ''
}
function Transfer-Put([string]$spec, [string]$file) { $script:Uploaded = [IO.File]::ReadAllText($file) }
function Get-AllocCarrier { return 'HERC01.CARRIER.JCL' }
function Write-Info($msg) { }
function Write-Progress2($ev, $text) { }

# a dataset "created" by the job answers LISTDS with its source's attributes
function Get-BackupAttrs([string]$ds) {
    if ($script:Created.ContainsKey($ds)) {
        $src = $script:Created[$ds]
        return $script:DsAttrs[$src]
    }
    return $script:DsAttrs[$ds]
}

Set-Content -Path $script:M.Manifest -Value @'
{
  "version": 1,
  "root": "mvs",
  "generated": "2026-12-08T00:00:00Z",
  "datasets": [
    {"name": "HERC01.LOADLIB", "kind": "PO", "recfm": "U", "lrecl": "0", "blksize": "6144", "volser": "TSO001"}
  ],
  "files": [
    {"id": "HERC01.LOADLIB/MODA", "ds": "HERC01.LOADLIB", "member": "MODA", "kind": "MEM", "sha256": "aa", "bytes": 10, "synced_at": "2026-12-08T00:00:00Z"}
  ],
  "skipped": [],
  "ignored": [],
  "backups": [
    {"id": "HERC01.LOADLIB", "to": "HERC01.LOADLIB.D261205", "at": "2026-12-05T09:00:00Z", "job": "JOB00001", "ok": true}
  ]
}
'@

Write-Output '== the JCL'
$out = (Invoke-Backup @('HERC01.LOADLIB') 'D%y%m%d' '' $true '') -join "`n"
Check 'PO goes through IEBCOPY' ($out -match 'EXEC PGM=IEBCOPY')
Check 'it copies an entire PDS' ($out -match 'COPY INDD=IN,OUTDD=OUT')
Check 'the volume comes from the source' ($out -match 'VOL=REF=HERC01.LOADLIB')
Check 'the DCB comes from the source' ($out -match 'DCB=HERC01.LOADLIB')
$out = (Invoke-Backup @('HERC01.SEQ.DATA') 'D%y%m%d' '' $true '') -join "`n"
Check 'PS goes through IEBGENER' ($out -match 'EXEC PGM=IEBGENER')

Write-Output '== guards'
Push-Location $proj
$script:Json = $true
$old = (Invoke-Backup @('HERC01.LOADLIB@HERC01.LOADLIB.D260101') 'D%y%m%d' '' $true '') -join "`n"
Check 'an existing target is skipped' ($old -match 'already exists')
$bad = (Invoke-Backup @('HERC01.LOADLIB@HERC01.LOADLIB') 'D%y%m%d' '' $true '') -join "`n"
Check 'a target equal to the source is refused' ($bad -match 'target is the dataset itself')
$missing = (Invoke-Backup @('HERC01.NOSUCH') 'D%y%m%d' '' $true '') -join "`n"
Check 'a missing dataset is refused' ($missing -match 'not catalogued')

Write-Output '== submit and record'
$null = Invoke-Backup @('HERC01.LOADLIB@HERC01.BKPME.D261208') 'D%y%m%d' '' $false ''
Check 'the carrier receives JCL' ($script:Uploaded -match 'EXEC PGM=IEBCOPY')
$man = Get-Content $script:M.Manifest -Raw
if ($env:BKP_DEBUG) { Write-Output $man }
Check 'the manifest records the backup' ($man -match '"to": "HERC01.BKPME.D261208"')
Check 'the record carries the job id' ($man -match '"job": "JOB00042"')
Check 'the files section survived' ($man -match 'HERC01.LOADLIB/MODA')
Check 'the old backup is still recorded' ($man -match 'HERC01.LOADLIB.D261205')
Check 'the manifest is still valid JSON' ($null -ne (ConvertFrom-Json $man))
Check 'no bogus backups from file records' (([regex]::Matches($man, '"to": ')).Count -eq 2)

Write-Output '== the host scan behind l'
$list = (Invoke-Backup @() '' '' $false 'HERC01.LOADLIB')
Check 'it finds backups below the dataset' (($list -join "`n") -match 'HERC01.LOADLIB.D261208')
Check 'and older ones too' (($list -join "`n") -match 'HERC01.LOADLIB.D261201')
Check 'it ignores names that are not backups' (-not (($list -join "`n") -match 'SAVE.MODA'))

Pop-Location
Write-Output '== VSAM clusters'
$script:Json = $false
Push-Location $proj
$out = (Invoke-Backup @('HERC01.VS.KSDS') 'D%y%m%d' '' $true '') -join "`n"
Pop-Location
Check 'a KSDS is planned through IDCAMS' ($out -match 'EXEC PGM=IDCAMS')
Check 'the copy uses MODEL(src)' ($out -match 'MODEL\(HERC01\.VS\.KSDS\)')
Check 'and the source volume' ($out -match 'VOLUMES\(TSO001\)')
Check 'then REPRO' ($out -match 'REPRO INFILE\(IN\) OUTFILE\(OUT\)')
Check 'no IEBCOPY for VSAM' (-not ($out -match 'IEBCOPY'))

$script:Json = $true
Push-Location $proj
$skipAix = (Invoke-Backup @('HERC01.VS.AIX') 'D%y%m%d' '' $true '') -join "`n"
Pop-Location
Check 'an AIX cluster is skipped with a reason' ($skipAix -match 'alternate index')
$script:Json = $false

$script:Json = $false
Push-Location $proj
$script:Uploaded = ''
$null = Invoke-Backup @('HERC01.VS.KSDS@HERC01.VS.KSDS.B1') 'D%y%m%d' '' $false ''
Pop-Location
Check 'the VSAM backup job contains DEFINE' ($script:Uploaded -match 'DEFINE CLUSTER \(NAME\(HERC01\.VS\.KSDS\.B1\)')
Check 'and REPRO' ($script:Uploaded -match 'REPRO INFILE\(IN\) OUTFILE\(OUT\)')
Check 'the copy exists in the catalog afterwards' ($script:Vsam.ContainsKey('HERC01.VS.KSDS.B1'))

Push-Location $proj
$dry = (Invoke-Restore 'HERC01.VS.KSDS' 'HERC01.VS.KSDS.B1' 'HERC01.VS.REST' $false $true '') -join "`n"
Pop-Location
Check 'restore defines the restored cluster' ($dry -match 'NAME\(HERC01\.VS\.REST\)')
Check 'from the backup' ($dry -match 'MODEL\(HERC01\.VS\.KSDS\.B1\)')
Check 'and does not delete anything' (-not ($dry -match 'DELETE'))

Push-Location $proj
$script:Json = $false
$rdry = (Invoke-Restore 'HERC01.VS.KSDS' 'HERC01.VS.KSDS.B1' 'HERC01.VS.KSDS' $true $true '') -join "`n"
Pop-Location
Check 'restore --replace deletes the cluster first' ($rdry -match 'DELETE HERC01\.VS\.KSDS CLUSTER')
Check 'then redefines it from the backup' ($rdry -match 'MODEL\(HERC01\.VS\.KSDS\.B1\)')

Push-Location $proj
$script:Json = $false
$res = (Invoke-Restore 'HERC01.VS.KSDS' 'HERC01.VS.KSDS.B1' 'HERC01.VS.REST' $false $false '') -join "`n"
Pop-Location
Check 'a real restore reports ok' ($res -match 'ok')

Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("{0} passed, {1} failed" -f $script:count, $script:failed)
if ($script:failed -gt 0) { exit 1 }
