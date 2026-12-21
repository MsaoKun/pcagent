# Run the real GUI Start worker without loading WinForms, touching a process,
# or changing a live Funnel. Only its OS, key and snapshot probes are replaced.
$ErrorActionPreference = 'Stop'
$gui = Join-Path $PSScriptRoot 'pcagent-gui.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('pcagent-login-test-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($gui, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "GUI parse error: $errors" }
    $workerFunction = $ast.Find({ param($n)
        $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-StatusWorker'
    }, $true)
    . ([scriptblock]::Create($workerFunction.Extent.Text))
    $script:CommonPath = Join-Path $root 'mock-common.ps1'
    $common = (Join-Path $PSScriptRoot 'pcagent-common.ps1').Replace("'", "''")
    $mocks = @'
$script:case = ConvertFrom-Json ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'case.json')))
$script:traceFile = Join-Path $PSScriptRoot 'trace.txt'
function Trace([string]$Event) { [IO.File]::AppendAllText($script:traceFile, "$Event`n") }
function Read-KeyInfo { return @{ CREDENTIAL_ID='synthetic' } }
function Get-PcagentConfig { return @{ KEY_FOLDER='mock'; LISTEN='127.0.0.1:18787'; MCP_ENABLED='false'; DATA_DIR='mock'; INSTALL_DIR='mock' } }
function Get-PcagentFolderLink { return [pscustomobject]@{ Ok=$true; State='registered'; KeyId='synthetic' } }
function Get-PcagentRuntimeState { return [pscustomobject]@{ Running=$script:case.local -eq 'running'; Stopped=$script:case.local -eq 'stopped' } }
function Get-ExePath { return 'mock-pcagent.exe' }
function Test-Path { param($LiteralPath); return $LiteralPath -eq 'mock-pcagent.exe' }
function Start-Process {
    param($FilePath,$ArgumentList,$WorkingDirectory,$WindowStyle)
    if ($FilePath -ne 'mock-pcagent.exe' -or $ArgumentList -notlike 'serve *') { throw 'unexpected launch' }
    Trace 'launch'; $script:case.local = 'running'
}
function Get-PcagentMcpView { return [pscustomobject]@{ State='off' } }
function Test-PcagentKeyConnection {
    param($KeyDirectory,$Config,$ExpectedKeyId)
    Trace 'auth'
    return @{ Verified=$script:case.auth -and $script:case.funnel -eq 'off' -and $ExpectedKeyId -eq 'synthetic' }
}
function Get-Command {
    [CmdletBinding()]param($Name,$CommandType)
    if ($Name -ne 'tailscale.exe') { throw 'unexpected executable' }
    return [pscustomobject]@{ Source='mock-tailscale.exe' }
}
function Invoke-Captured {
    param($FilePath,$ArgumentList,$TimeoutMs)
    if ($FilePath -ne 'mock-tailscale.exe') { throw 'unexpected native command' }
    $cmd = $ArgumentList -join ' '
    $exit = 0; $out = ''
    switch -Exact ($cmd) {
        'funnel status --json' {
            $out = switch ($script:case.funnel) {
                'on' { '{"Web":{"node.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:18787"}}}},"AllowFunnel":{"node.ts.net:443":true}}' }
                'occupied' { '{"Web":{"node.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9090"}}}},"AllowFunnel":{"node.ts.net:443":true}}' }
                'off' { '{}' }
                default { 'invalid' }
            }
        }
        'funnel status' {
            if ($script:case.funnel -eq 'text-only') { $out = "Funnel on`n / proxy http://127.0.0.1:18787" } else { $exit = 1 }
        }
        'funnel --https=443 off' {
            Trace 'off'
            if ($script:case.offResult -eq 'ok') { $script:case.funnel = 'off' }
            elseif ($script:case.offResult -eq 'error') { $exit = 1 }
        }
        'funnel --https=443 --bg 127.0.0.1:18787' { Trace 'publish'; $script:case.funnel = 'on' }
        default { throw "unexpected native arguments: $cmd" }
    }
    return [pscustomobject]@{ ExitCode=$exit; Output=$out; Error='' }
}
function Invoke-PcagentStopProcess { Trace 'FULL-STOP'; throw 'unpublish must not enter full stop' }
function Get-PcagentSnapshot { return [pscustomobject]@{ Runtime=(Get-PcagentRuntimeState); Funnel=(Get-TailscaleFunnelState) } }
'@
    [IO.File]::WriteAllText($script:CommonPath, ". '$common'`n$mocks", (New-Object Text.UTF8Encoding($true)))
    function Check-Start($Local, $Funnel, $Auth, $OffResult, $Success, $Trace, $Action='start') {
        $state = @{ local=$Local; funnel=$Funnel; auth=$Auth; offResult=$OffResult }
        [IO.File]::WriteAllText((Join-Path $root 'case.json'), ($state | ConvertTo-Json))
        $traceFile = Join-Path $root 'trace.txt'
        [IO.File]::WriteAllText($traceFile, '')
        $script:Worker = $null
        Start-StatusWorker $Action
        $w = $script:Worker
        try {
            if (-not $w.Async.AsyncWaitHandle.WaitOne(10000)) { $w.Pipeline.Stop(); throw 'worker timed out' }
            $rows = @($w.Pipeline.EndInvoke($w.Async))
            $actual = [IO.File]::ReadAllLines($traceFile) -join ','
            if ($rows.Count -ne 1 -or $null -eq $rows[0].Result -or $rows[0].Result.Ok -ne $Success -or $actual -cne $Trace) {
                throw "$Action($Local,$Funnel,$Auth,$OffResult): ok=$($rows[0].Result.Ok), trace=[$actual], message=$($rows[0].Result.Message); expected ok=$Success, trace=[$Trace]"
            }
        } finally { $w.Pipeline.Dispose(); $script:Worker = $null }
    }
    Check-Start stopped on       $true  ok    $true  'off,launch,auth,publish'
    Check-Start stopped off      $true  ok    $true  'launch,auth,publish'
    Check-Start running off      $true  ok    $true  'auth,publish'
    Check-Start stopped on       $false ok    $false 'off,launch,auth'
    Check-Start stopped occupied $true  ok    $false ''
    Check-Start stopped unknown  $true  ok    $false ''
    Check-Start stopped text-only $true ok    $false ''
    Check-Start unknown on       $true  ok    $false ''
    Check-Start running on       $true  ok    $false ''
    Check-Start stopped on       $true  error $false 'off'
    Check-Start stopped on       $true  stuck $false 'off'
    # The GUI rendered "公開解除" when stopped. A resident executor may have
    # started since. A stale click must never dispatch full stop or unpublish.
    Check-Start running on       $true ok $false '' 'unpublish'
    Check-Start stopped occupied $true ok $false '' 'unpublish'
    Check-Start stopped on       $true ok $true 'off' 'unpublish'
    Write-Host 'GUI worker: all 11 startup and 3 unpublish cases passed'
} finally {
    [IO.Directory]::Delete($root, $true)
}
