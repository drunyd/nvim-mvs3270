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
$script:Uploaded = ''
$script:Created = @{}

function Require-Password { }
function Start-Logon { }
function Invoke-TsoCommand([string]$cmd) {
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
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("{0} passed, {1} failed" -f $script:count, $script:failed)
if ($script:failed -gt 0) { exit 1 }
