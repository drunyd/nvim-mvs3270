# An upload whose local file is still held open by another process must NOT be reported as a
# failed transfer: the host already accepted the bytes. It is a note in the log.
param()
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
. (Join-Path $here 'lib/mvs3270-core.ps1')

$script:S.ScriptPort = 1; $script:S.User = 'HERC01'; $script:S.Quiet = $true
$script:capturedLog = @()
function Invoke-Action([string]$a) { return @() }      # every action "succeeds"
function Enter-Ready { }
function Wait-TransferUnlock { }
function Wait-FileReady { param([string]$p, [int]$t) return $false }   # something holds the file
function Add-Log([string]$m) { $script:capturedLog += $m }

$pass = 0; $fail = 0
function Check([string]$label, [bool]$ok) {
    if ($ok) { $script:count++; Write-Output ("  ok   " + $label) }
    else { $script:failed++; Write-Output ("  FAIL " + $label) }
}
$script:count = 0; $script:failed = 0

$f = Join-Path ([IO.Path]::GetTempPath()) ('tput-' + [Guid]::NewGuid().ToString('N') + '.txt')
Set-Content -Path $f -Value 'x'
$threw = $false
try { Transfer-Put 'HERC01.X(Y)' $f } catch { $threw = $true }
Check 'a held local file does not fail the upload' (-not $threw)
Check 'and the wait is recorded as a note' ([bool](($script:capturedLog -join "`n") -match 'still open in another process'))

# a failed GET is still a failure (the downloaded file may be half written)
$script:capturedLog = @()
$threw = $false
try { Transfer-Get 'HERC01.X(Y)' $f } catch { $threw = $true }
Check 'a held download is still reported' ($threw)

Remove-Item -Force $f -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("{0} passed, {1} failed" -f $script:count, $script:failed)
if ($script:failed -gt 0) { exit 1 }
