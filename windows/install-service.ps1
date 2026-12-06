# Optional Windows service installation. Run locally as administrator.
# Does not start the service or enable Funnel. Use a dedicated non-admin account.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][System.Management.Automation.PSCredential]$Credential)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this installer in an elevated Windows PowerShell session.'
}
if ($Credential.UserName -match '^(?:NT AUTHORITY\\|BUILTIN\\)?(?:SYSTEM|LocalSystem|LocalService|NetworkService|Administrators?)$') {
    throw 'Use a dedicated non-administrator account, not a built-in service identity.'
}
if (Get-Service -Name pcagent -ErrorAction SilentlyContinue) { throw 'pcagent service already exists.' }
$cfg = Get-PcagentConfig
$exe = Get-ExePath 'pcagent.exe'
if (-not (Test-Path -LiteralPath $exe)) { throw 'pcagent.exe is missing.' }
$state = Get-PcagentRuntimeState
if (-not $state.Stopped) { throw 'Stop the existing pcagent instance and verify its port is closed before installation.' }
if ((Get-TailscaleFunnelState) -ne 'off') { throw 'Verify Funnel is off before installation.' }
$argsForService = @($exe,'service','--data-dir',$cfg['DATA_DIR'],'--listen',$cfg['LISTEN'],'--install-dir',$cfg['INSTALL_DIR'],'--timeout','300','--max-jobs','4')
$binaryPath = Join-NativeArguments $argsForService
# Ensure the executable path is explicitly quoted even if it has no spaces.
if (-not $binaryPath.StartsWith('"')) { $binaryPath = '"' + $exe + '"' + $binaryPath.Substring($exe.Length) }
New-Service -Name 'pcagent' -DisplayName 'pcagent (remote PC operations)' -BinaryPathName $binaryPath -Credential $Credential -StartupType Manual | Out-Null
Write-Host 'pcagent service registered (Manual). Start it from the GUI after verifying account permissions.'
