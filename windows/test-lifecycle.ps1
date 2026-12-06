# Isolated lifecycle tests; never touch a live service, process, or Funnel.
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

# Override process/service/network probes and native invocation locally.
$script:Calls = @()
$script:Service = 'Absent'
$script:Funnel = 'on'
$script:ExitCode = 0
$script:Stopped = $true
$script:Running = $true
function Get-PcagentServiceState { return $script:Service }
function Get-PcagentProcessState { return [pscustomobject]@{ Ids = @(1234); Unknown = $false } }
function Get-TailscaleFunnelState { return $script:Funnel }
function Get-PcagentConfig { return @{ LISTEN = '127.0.0.1:18787' } }
function Get-Command {
    [CmdletBinding()]param([string]$Name, $CommandType)
    return [pscustomobject]@{ Source = 'mock-tailscale.exe' }
}
function Get-PcagentRuntimeState {
    return [pscustomobject]@{ Service = $script:Service; Stopped = $script:Stopped; Running = $script:Running; ProcessIds = @(1234); ProcessUnknown = $false; Port = 'open' }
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
$script:Service = 'Running'
$script:Funnel = 'on'
$script:Stopped = $true
$script:Calls = @()
$r = Stop-PcagentServer
Assert-Equal $r.Ok $true 'verified service stop'
Assert-Equal ($script:Calls -contains 'stop pcagent') $true 'SCM stop'
Assert-Equal ($script:Calls -contains '/PID 1234 /T /F') $false 'do not kill managed service'
$script:Service = 'Stopped'
$script:Running = $false
$script:Stopped = $true
$script:Funnel = 'off'
$r = Start-PcagentServer
Assert-Equal $r.Ok $false 'startup without readiness is failure'
$script:Running = $true
$script:Stopped = $false
$r = Start-PcagentServer
Assert-Equal $r.Ok $true 'healthy server with verified Funnel'
Write-Host 'Lifecycle mock tests passed'
