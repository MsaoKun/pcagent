# Windows hosted-runner only: disposable service, loopback port and no keys.
[CmdletBinding()]
param([Parameter(Mandatory=$true)][string]$ExePath)
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_OS -ne 'Windows' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'This test is restricted to disposable GitHub-hosted Windows runners.'
}
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
if (Get-Service -Name pcagent -ErrorAction SilentlyContinue) { throw 'Existing service: refusing to modify it.' }
$root = Join-Path $env:RUNNER_TEMP ('pcagent-scm-' + [guid]::NewGuid().ToString('N'))
$created = $false
$sc = "$env:SystemRoot\System32\sc.exe"
$acl = "$env:SystemRoot\System32\icacls.exe"
function Invoke-Checked($FilePath, [string[]]$Arguments) {
    $r = Invoke-Captured -FilePath $FilePath -ArgumentList $Arguments
    if ($r.ExitCode -ne 0) { throw "Native command failed: $(Split-Path -Leaf $FilePath), exit $($r.ExitCode)" }
}
function Wait-ServiceState([string]$Wanted) {
    $deadline = [DateTime]::UtcNow.AddSeconds(25)
    do {
        if ((Get-Service -Name pcagent).Status.ToString() -eq $Wanted) { return }
        Start-Sleep -Milliseconds 250
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "Service did not reach $Wanted"
}
try {
    [void](New-Item -ItemType Directory -Path $root)
    $data = Join-Path $root 'data'
    [void](New-Item -ItemType Directory -Path $data)
    $exe = Join-Path $root 'pcagent.exe'
    Copy-Item -LiteralPath $ExePath -Destination $exe
    # Test only, with a built-in restricted account on a disposable runner.
    Invoke-Checked $acl @($root,'/grant','*S-1-5-19:(OI)(CI)RX')
    Invoke-Checked $acl @($data,'/grant','*S-1-5-19:(OI)(CI)M')
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    $listen = "127.0.0.1:$port"
    $binary = Join-NativeArguments @($exe,'service','--data-dir',$data,'--listen',$listen,'--install-dir',$root)
    if (-not $binary.StartsWith('"')) { $binary = '"' + $exe + '"' + $binary.Substring($exe.Length) }
    Invoke-Checked $sc @('create','pcagent','binPath=',$binary,'start=','demand','obj=','NT AUTHORITY\LocalService')
    $created = $true
    for ($i = 0; $i -lt 2; $i++) {
        Invoke-Checked $sc @('start','pcagent')
        Wait-ServiceState 'Running'
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        do {
            $alive = Test-PcagentHttpAlive -Listen $listen
            if ($alive) { break }
            Start-Sleep -Milliseconds 250
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not $alive) { throw 'Service has no pcagent HTTP response.' }
        Invoke-Checked $sc @('stop','pcagent')
        Wait-ServiceState 'Stopped'
        if ((Get-PcagentPortState -Listen $listen) -ne 'closed') { throw 'Listener remains after SCM stop.' }
    }
    Write-Host 'SCM service start/stop/restart passed (isolated loopback only)'
} finally {
    if ($created) {
        $service = Get-Service -Name pcagent -ErrorAction SilentlyContinue
        if ($service -and $service.Status -ne 'Stopped') {
            try { Invoke-Checked $sc @('stop','pcagent'); Wait-ServiceState 'Stopped' } catch { Write-Warning 'Service cleanup stop failed' }
        }
        Invoke-Checked $sc @('delete','pcagent')
    }
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
