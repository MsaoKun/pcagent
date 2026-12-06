# Exercise the real child process from a GUI-style runspace using only
# disposable mock common scripts; no taskkill against pcagent or Funnel.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
function Assert-True($Condition, [string]$Name) {
    if (-not $Condition) { throw "FAILED: $Name" }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ("pcagent stop '日本語 " + [guid]::NewGuid().ToString('N'))
$common = Join-Path $root 'mock-common.ps1'
$realCommon = Join-Path $PSScriptRoot 'pcagent-common.ps1'
function Write-Mock([string]$Body) {
    [IO.File]::WriteAllText($common, $Body, (New-Object Text.UTF8Encoding($true)))
}
function Invoke-FromRunspace([int]$TimeoutMs = 15000) {
    $ps = [PowerShell]::Create()
    try {
        [void]$ps.AddScript({
            param($real, $mock, $timeout)
            $ErrorActionPreference = 'Stop'
            . $real
            Invoke-PcagentStopProcess -CommonPath $mock -TimeoutMs $timeout
        }.ToString()).AddArgument($realCommon).AddArgument($common).AddArgument($TimeoutMs)
        $async = $ps.BeginInvoke()
        $items = @($ps.EndInvoke($async))
        Assert-True ($items.Count -eq 1) 'exactly one result'
        return $items[0]
    } finally { $ps.Dispose() }
}
try {
    [void](New-Item -ItemType Directory -Path $root)
    Write-Mock @'
function Stop-PcagentServer {
    [pscustomobject]@{
        Ok=$true; Message='停止確認済み'; Stopped=$true; Port='closed'; Funnel='off'
        ProcessIds=@(); ProcessUnknown=$false
        Commands=@([pscustomobject]@{Command='taskkill PID 1234';ExitCode=0})
    }
}
'@
    $r = Invoke-FromRunspace
    Assert-True ($r.Ok -and $r.ExitCode -eq 0 -and $r.Port -eq 'closed' -and $r.Funnel -eq 'off') 'success result'
    Assert-True ($r.WorkerPid -ne $PID -and $r.WorkerSession -eq [Diagnostics.Process]::GetCurrentProcess().SessionId) 'different process same session'
    Assert-True ($r.Message -match '停止確認済み' -and $r.Message -match 'taskkill PID 1234=0') 'Japanese output and native exit code'

    Write-Mock @'
function Stop-PcagentServer {
    [pscustomobject]@{
        Ok=$false; Message='停止失敗'; Stopped=$false; Port='open'; Funnel='off'
        ProcessIds=@(1234); ProcessUnknown=$false
        Commands=@([pscustomobject]@{Command='taskkill PID 1234';ExitCode=5})
    }
}
'@
    $r = Invoke-FromRunspace
    Assert-True (-not $r.Ok -and $r.ExitCode -eq 1 -and $r.Port -eq 'open' -and $r.Funnel -eq 'off') 'partial failure'
    Assert-True ($r.Message -match 'taskkill PID 1234=5') 'native failure exit code'

    Write-Mock @'
function Stop-PcagentServer { throw 'DO_NOT_DISPLAY_RAW_EXCEPTION' }
'@
    $r = Invoke-FromRunspace
    Assert-True (-not $r.Ok -and $r.ExitCode -eq 2 -and $r.Message -notmatch 'DO_NOT_DISPLAY_RAW_EXCEPTION') 'child exception'

    Write-Mock @'
function Stop-PcagentServer { exit 0 }
'@
    $r = Invoke-FromRunspace
    Assert-True (-not $r.Ok -and $r.ExitCode -eq 0) 'zero exit without structured output is not success'

    Write-Mock @'
function Stop-PcagentServer {
    [pscustomobject]@{
        Ok=$true; Message='invalid success'; Stopped=$false; Port='open'; Funnel='on'
        ProcessIds=@(1234); ProcessUnknown=$false; Commands=@()
    }
}
'@
    $r = Invoke-FromRunspace
    Assert-True (-not $r.Ok) 'inconsistent success rejected'

    Write-Mock @'
function Stop-PcagentServer { Start-Sleep -Seconds 30 }
'@
    $r = Invoke-FromRunspace -TimeoutMs 1500
    Assert-True (-not $r.Ok -and $r.ExitCode -eq -1 -and $r.Message -match 'タイムアウト') 'timeout reported'

    Remove-Item -LiteralPath $common -Force
    $r = Invoke-FromRunspace
    Assert-True (-not $r.Ok -and $null -eq $r.ExitCode -and $r.Message -match '起動に失敗') 'missing script reported'

    $gui = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'pcagent-gui.ps1'))
    Assert-True ($gui -match '''stop''\s*\{\s*\$result = Invoke-PcagentStopProcess -CommonPath \$common') 'GUI uses child delegate'
    Write-Host 'Independent stop process tests passed'
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
