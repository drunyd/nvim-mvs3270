# Offline test for the PowerShell login script engine (lib/mvs3270-core.ps1).
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSScriptRoot
. (Join-Path $here 'lib/mvs3270-core.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('loginps-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

$script:passed = 0; $script:failed = 0
function Check([string]$label, [bool]$ok) {
    if ($ok) { $script:passed++; Write-Output ("  ok   " + $label) } else { $script:failed++; Write-Output ("  FAIL " + $label) }
}

# simulated terminal
$script:Screen = 'VTAM LOGON ===>'
$script:Actions = @()
function Invoke-Action([string]$a) {
    $script:Actions += $a
    switch ($a) {
        'String("LOGON APPLID(TSOX)")' { $script:Screen = 'IKJ56700A ENTER USERID -' }
        'String("HERC01")'             { $script:Screen = 'ENTER CURRENT PASSWORD FOR HERC01' }
        'String("CUL8TR")'             { $script:Screen = 'WELCOME TO TSO ***' }
        'Clear'                        { $script:Screen = '' }
        'Enter'                        { if ($script:Screen -match 'WELCOME') { $script:Screen = 'READY' } }
    }
    return @()
}
function Get-Screen { return $script:Screen }
function Wait-Pattern([string]$p, [int]$t = 1000) { return [bool]($script:Screen -match $p) }
function Write-Diag($m) { }
function Write-Verbose2($m) { }
function Invoke-ReachReady { throw 'the walk should not be needed here' }

$script:S.User = 'HERC01'; $script:S.Pass = 'CUL8TR'; $script:S.Applid = 'TSOX'
$script:S.Host = '127.0.0.1'; $script:S.LoginTimeout = 1000
$script:S.LoginScript = ''; $script:S.LoginProfile = ''; $script:S.CredsSent = $false
$script:S.LastError = ''

Write-Output '== VTAM screen -> LOGON APPLID -> TSO'
$script:S.LoginScript = Join-Path $tmp 'vtam.login'
@(
  '# VTAM general logon screen'
  'wait:VTAM|Logon ===>'
  'type:LOGON APPLID(${APPLID})'
  'enter'
  'wait:IKJ56700A|ENTER USERID'
  'type:${USER}'
  'enter'
  'wait:PASSWORD'
  'type:${PASS}'
  'enter'
  'wait:READY|WELCOME'
) | Set-Content -Path $script:S.LoginScript -Encoding UTF8
$ok = Invoke-LoginScript
Check 'script runs to the end'            $ok
Check 'the VTAM command used the applid'  ($script:Actions -contains 'String("LOGON APPLID(TSOX)")')
Check 'the userid was substituted'        ($script:Actions -contains 'String("HERC01")')
Check 'the password was substituted'      ($script:Actions -contains 'String("CUL8TR")')
Check 'the password marks credentials'    $script:S.CredsSent
$iApp = [array]::IndexOf($script:Actions, 'String("LOGON APPLID(TSOX)")')
$iUser = [array]::IndexOf($script:Actions, 'String("HERC01")')
Check 'the order is command -> user'      ($iApp -ge 0 -and $iUser -gt $iApp)

Write-Output '== multi-field panel: type, tab, type'
$script:Actions = @(); $script:CredsSent = $false
$script:Screen = 'TSO/E LOGON ===>'
$script:S.LoginScript = Join-Path $tmp 'fields.login'
@('wait:TSO/E LOGON', 'type:${USER}', 'tab', 'type:${PASS}', 'enter', 'wait:READY') |
    Set-Content -Path $script:S.LoginScript -Encoding UTF8
$ok = Invoke-LoginScript
Check 'tab between the fields'            (($script:Actions[0..2] -join ' ') -eq 'String("HERC01") Tab String("CUL8TR")')

Write-Output '== field: positioning'
$script:Actions = @(); $script:CredsSent = $false
$script:Screen = 'TSO/E APPLICATION MENU'
$script:S.LoginScript = Join-Path $tmp 'pos.login'
@('wait:TSO/E', 'field:4,16:${USER}', 'field:5,16:${PASS}', 'enter', 'wait:READY') |
    Set-Content -Path $script:S.LoginScript -Encoding UTF8
$ok = Invoke-LoginScript
Check 'MoveCursor before typing'          ($script:Actions -contains 'MoveCursor(4,16)' -and $script:Actions -contains 'MoveCursor(5,16)')

Write-Output '== a failing step names itself'
$script:Screen = 'SOMETHING ELSE'
$script:S.LoginScript = Join-Path $tmp 'bad.login'
@('wait:VTAM LOGON', 'type:hello') | Set-Content -Path $script:S.LoginScript -Encoding UTF8
$ok = Invoke-LoginScript
Check 'the step fails'                    (-not $ok)
Check 'the error names step 1'            ($script:S.LastError -match 'step 1')

Write-Output '== profiles'
$script:S.LoginScript = ''
Check 'profile tk4 exists'                ((Get-LoginProfileLines 'tk4') -contains 'type:${PASS}')
Check 'profile vtam_applid has the command' (((Get-LoginProfileLines 'vtam_applid') -join "`n") -match 'LOGON APPLID')
Check 'unknown profile yields nothing'    ((Get-LoginProfileLines 'nope').Count -eq 0)

Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
Write-Output ''
Write-Output ("{0} passed, {1} failed" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
