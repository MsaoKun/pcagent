# Isolated lifecycle tests; never touch a live process, or Funnel.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
function Assert-Equal($Actual, $Expected, [string]$Name) {
    if ($Actual -ne $Expected) { throw "$Name failed: expected $Expected, got $Actual" }
}
$listen = '127.0.0.1:18787'
Assert-Equal (Convert-FunnelState '{}' $listen) 'off' 'empty config'
Assert-Equal (Convert-FunnelState 'null' $listen) 'off' 'null config'
Assert-Equal (Convert-FunnelState '{invalid' $listen) 'unknown' 'invalid config'
$on = '{"TCP":{"443":{"HTTPS":true}},"Web":{"node.example:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:18787"}}}},"AllowFunnel":{"node.example:443":true}}'
Assert-Equal (Convert-FunnelState $on $listen) 'on' 'matching public route'
Assert-Equal (Convert-FunnelState ($on.Replace(':18787',':12345')) $listen) 'occupied' 'foreign route'
Assert-Equal (Convert-FunnelState ($on.Replace('"node.example:443":true','"node.example:443":false')) $listen) 'off' 'private route'

& (Join-Path $PSScriptRoot 'test-gui-start.ps1')

# Override process/network probes and native invocation locally.
$script:Calls = @()
$script:Funnel = 'on'
$script:ExitCode = 0
$script:Stopped = $true
$script:Running = $true
function Get-PcagentProcessState { return [pscustomobject]@{ Ids = @(1234); Unknown = $false } }
function Get-TailscaleFunnelState { return $script:Funnel }
function Get-PcagentMcpView { return [pscustomobject]@{ State='off' } }
function Get-PcagentConfig { return @{ LISTEN = '127.0.0.1:18787'; DATA_DIR = 'mock-data'; INSTALL_DIR = 'mock-install' } }
function Get-ExePath { param([string]$Name); return "mock-$Name" }
function Test-Path { param([string]$LiteralPath); return $LiteralPath -eq 'mock-pcagent.exe' }
function Start-Process {
    param($FilePath,$ArgumentList,$WorkingDirectory,$WindowStyle)
    $script:Calls += "start $FilePath $ArgumentList"
}
function Get-Command {
    [CmdletBinding()]param([string]$Name, $CommandType)
    return [pscustomobject]@{ Source = 'mock-tailscale.exe' }
}
function Get-PcagentRuntimeState {
    return [pscustomobject]@{ Stopped = $script:Stopped; Running = $script:Running; ProcessIds = @(1234); ProcessUnknown = $false; Port = 'open' }
}
function Wait-PcagentRuntime { param([bool]$WantRunning); return (Get-PcagentRuntimeState) }
function Invoke-Captured {
    param($FilePath,$ArgumentList,$TimeoutMs)
    $script:Calls += ($ArgumentList -join ' ')
    if ($script:ExitCode -eq 0 -and $ArgumentList[-1] -eq 'off') { $script:Funnel = 'off' }
    if ($script:ExitCode -eq 0 -and $ArgumentList[0] -eq 'funnel' -and $ArgumentList -contains '--bg') { $script:Funnel = 'on' }
    return [pscustomobject]@{ ExitCode = $script:ExitCode; Output = ''; Error = '' }
}
$r = Stop-PcagentServer
Assert-Equal $r.Ok $true 'verified stop'
Assert-Equal ($script:Calls -contains '/PID 1234 /T /F') $true 'targeted taskkill'
$script:ExitCode = 5
$script:Stopped = $false
$script:Funnel = 'on'
$r = Stop-PcagentServer
Assert-Equal $r.Ok $false 'failed command and remaining listener'
$script:ExitCode = 0
$script:Calls = @()
$script:Funnel = 'off'
$script:Stopped = $true
$r = Stop-PcagentServer
Assert-Equal $r.Ok $true 'already-unpublished console stop'
Assert-Equal ($script:Calls -contains '/PID 1234 /T /F') $true 'stop console even without Funnel'
$script:Running = $false
$script:Stopped = $true
$script:Funnel = 'off'
$r = Start-PcagentServer
Assert-Equal $r.Ok $false 'startup without readiness is failure'
Assert-Equal (@($script:Calls | Where-Object { $_ -like 'start mock-pcagent.exe serve *' }).Count) 1 'console serve launched'
Assert-Equal $script:Funnel 'off' 'no publication before readiness'
$script:Running = $true
$script:Stopped = $false
$r = Start-PcagentServer
Assert-Equal $r.Ok $true 'healthy server with verified Funnel'
Write-Host 'Lifecycle mock tests passed'
