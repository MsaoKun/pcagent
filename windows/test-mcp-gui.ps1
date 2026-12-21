# Isolated MCP settings/startup/admin tests. No real processes or Funnel changes.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
function Assert-Equal($Actual, $Expected, [string]$Name) {
    if ($Actual -cne $Expected) { throw "$Name failed: expected $Expected, got $Actual" }
}
function Assert-Throws([scriptblock]$Action, [string]$Name) {
    $failed = $false
    try { [void](& $Action) } catch { $failed = $true }
    if (-not $failed) { throw "$Name did not fail" }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('pcagent-mcp-gui-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
$script:Root = $root
function Get-ScriptRoot { return $script:Root }
try {
    $cfg = Get-PcagentConfig
    Assert-Equal $cfg['MCP_ENABLED'] 'false' 'missing settings default'
    $settings = Get-SettingsPath
    [IO.File]::WriteAllText($settings, "INSTALL_DIR=.`nDATA_DIR=data`nKEY_FOLDER=drive`nFUNNEL_URL=https://override.invalid/`n", (New-Object Text.UTF8Encoding($true)))
    $cfg = Get-PcagentConfig
    Assert-Equal $cfg['MCP_ENABLED'] 'false' 'legacy settings default'
    $oldFolder = $cfg['KEY_FOLDER']
    foreach ($bad in @('', 'http://node.tail.ts.net/', 'https://node.tail.ts.net:8443/', 'https://node.tail.ts.net/mcp', 'https://node.tail.ts.net/?x=1', 'https://x@node.tail.ts.net/', 'https://example.invalid/')) {
        Assert-Equal (Get-PcagentMcpOrigin -Url $bad) '' "reject non-Funnel origin $bad"
    }
    Assert-Equal (Get-PcagentMcpOrigin -Url 'https://node.tail.ts.net/') 'https://node.tail.ts.net' 'canonical machine origin'
    $script:Calls = @()
    $script:MachineURL = 'https://node.tail.ts.net/'
    $script:Stopped = $true
    $script:Running = $false
    $script:Funnel = 'off'
    $script:Ready = $true
    $script:View = 'on'
    $script:AdminExit = 0
    $script:AdminOutput = '[]'
    function Get-FunnelUrl {
        param([switch]$Actual)
        if ($Actual) { return $script:MachineURL }
        return (Get-PcagentConfig)['FUNNEL_URL']
    }
    function Get-PcagentRuntimeState {
        return [pscustomobject]@{ Stopped=$script:Stopped; Running=$script:Running; ProcessIds=@(); ProcessUnknown=$false; Port='closed' }
    }
    function Get-TailscaleFunnelState { return $script:Funnel }
    function Get-ExePath { param([string]$Name) return (Join-Path $script:Root $Name) }
    function Start-Process {
        param($FilePath,$ArgumentList,$WorkingDirectory,$WindowStyle)
        $script:Calls += [pscustomobject]@{ Kind='start'; Args=$ArgumentList }
    }
    function Wait-PcagentRuntime {
        param([bool]$WantRunning)
        return [pscustomobject]@{ Running=$script:Ready; Stopped=(-not $script:Ready) }
    }
    function Get-PcagentMcpView {
        param($Config,$Runtime,$Origin)
        return [pscustomobject]@{ State=$script:View; Origin=$Origin }
    }
    function Get-Command {
        [CmdletBinding()]param([string]$Name, $CommandType)
        return [pscustomobject]@{ Source='mock-tailscale.exe' }
    }
    function Invoke-Captured {
        param($FilePath,$ArgumentList,$TimeoutMs,[switch]$Utf8Output)
        $script:Calls += [pscustomobject]@{ Kind='native'; Path=$FilePath; Args=@($ArgumentList); Utf8=[bool]$Utf8Output }
        if ($ArgumentList[0] -eq 'funnel') {
            $script:Funnel = 'on'
            return [pscustomobject]@{ ExitCode=0; Output=''; Error='' }
        }
        return [pscustomobject]@{ ExitCode=$script:AdminExit; Output=$script:AdminOutput; Error='not for display' }
    }
    [IO.File]::WriteAllText((Get-ExePath 'pcagent.exe'),'test only')
    $r = Start-PcagentServer -KeepFunnelOff
    Assert-Equal $r.Ok $true 'legacy start'
    Assert-Equal ($script:Calls[-1].Args -match '--mcp-public-url') $false 'disabled no MCP flag'
    $script:Calls = @()
    $cfg = Set-PcagentMcpEnabled -Enabled $true
    Assert-Equal $cfg['MCP_ENABLED'] 'true' 'enable saved'
    Assert-Equal (Get-PcagentConfig)['MCP_ENABLED'] 'true' 'enable persisted'
    Assert-Equal (Get-PcagentConfig)['KEY_FOLDER'] $oldFolder 'key folder retained'
    Assert-Equal (Get-PcagentConfig)['FUNNEL_URL'] 'https://override.invalid/' 'handoff override retained'
    Assert-Equal $script:Calls.Count 0 'saving never launches or publishes'
    Assert-Equal (Get-PcagentMcpOrigin) 'https://node.tail.ts.net' 'ignore handoff URL'
    $r = Start-PcagentServer -KeepFunnelOff
    Assert-Equal $r.Ok $true 'MCP local start'
    Assert-Equal ($script:Calls[-1].Args -match '--mcp-public-url\s+https://node\.tail\.ts\.net(?:\s|$)') $true 'actual machine flag'
    Assert-Equal $script:Funnel 'off' 'local start stays private'
    $script:View = 'unknown'
    $script:Calls = @()
    $r = Start-PcagentServer
    Assert-Equal $r.Ok $false 'unverified issuer blocks publication'
    Assert-Equal @($script:Calls | Where-Object Kind -eq 'native').Count 0 'no Funnel action after verification failure'
    $script:View = 'on'
    $script:MachineURL = ''
    $script:Calls = @()
    $r = Start-PcagentServer
    Assert-Equal $r.Ok $false 'missing URL fails closed'
    Assert-Equal $script:Calls.Count 0 'no launch without URL'
    $script:MachineURL = 'https://node.tail.ts.net/'
    $script:Stopped = $false
    $script:Running = $true
    Assert-Throws { Set-PcagentMcpEnabled -Enabled $false } 'running change rejected'
    Assert-Equal (Get-PcagentConfig)['MCP_ENABLED'] 'true' 'running setting unchanged'
    $script:Running = $false
    $script:Stopped = $true
    [void](Set-PcagentMcpEnabled -Enabled $false)
    Assert-Equal (Get-PcagentConfig)['MCP_ENABLED'] 'false' 'disabled saved'
    $script:Stopped = $false
    $script:Running = $true
    $script:View = 'on'
    $script:Calls = @()
    $r = Start-PcagentServer
    Assert-Equal $r.Ok $false 'disabled setting cannot publish existing enabled runtime'
    Assert-Equal $script:Calls.Count 0 'no publication on runtime mismatch'
    $script:View = 'off'
    $r = Start-PcagentServer
    Assert-Equal $r.Ok $true 'disabled existing runtime can be published'
    $script:Funnel = 'off'
    $script:Stopped = $true
    $script:Running = $false
    $script:Calls = @()
    $id = 'req_' + ('a' * 43)
    $gid = 'grant_' + ('b' * 43)
    foreach ($empty in @('[]', '[ ]', " [`r`n] ")) {
        $script:AdminOutput = $empty
        $rows = @(Invoke-PcagentMcpAdmin -Action list)
        Assert-Equal $rows.Count 0 'empty JSON array is zero pipeline rows'
    }
    $script:AdminOutput = '[{"request_id":"' + $id + '","client_name_unverified":"日本語"}]'
    $rows = @(Invoke-PcagentMcpAdmin -Action list)
    Assert-Equal $rows.Count 1 'list count'
    Assert-Equal $rows[0].request_id $id 'full request id'
    Assert-Equal $rows[0].client_name_unverified '日本語' 'JSON list'
    $argsList = $script:Calls[-1].Args
    Assert-Equal ($argsList -join '|') ("admin|mcp|--data-dir|" + (Get-PcagentConfig)['DATA_DIR'] + "|--public-url|https://node.tail.ts.net|list") 'exact local command'
    Assert-Equal $script:Calls[-1].Utf8 $true 'UTF8 output'
    $script:AdminOutput = '[{"grant_id":"' + $gid + '","revoked":"false"}]'
    $rows = @(Invoke-PcagentMcpAdmin -Action list)
    Assert-Equal $rows.Count 1 'single grant is one row'
    Assert-Equal $rows[0].grant_id $gid 'single grant ID preserved'
    $script:AdminOutput = '[{"request_id":"' + $id + '"},{"grant_id":"' + $gid + '","revoked":"false"}]'
    $rows = @(Invoke-PcagentMcpAdmin -Action list)
    Assert-Equal $rows.Count 2 'two objects are two rows'
    Assert-Equal $rows[0].request_id $id 'first request ID preserved'
    Assert-Equal $rows[1].grant_id $gid 'second grant ID preserved'
    foreach ($badList in @('[[]]', '[null]', '[{}]', '[1]', '["text"]', '[{"grant_id":""}]',
        ('[{"grant_id":"' + $gid + '","request_id":"' + $id + '"}]'),
        ('[{"grant_id":["' + $gid + '"]}]'),
        ('[{"request_id":"' + $id + '"},{}]'))) {
        $script:AdminOutput = $badList
        Assert-Throws { Invoke-PcagentMcpAdmin -Action list } 'invalid row fails closed'
    }
    $script:AdminOutput = '[]'
    foreach ($action in @('open','close')) {
        [void](Invoke-PcagentMcpAdmin -Action $action)
        Assert-Equal $script:Calls[-1].Path (Get-ExePath 'pcagent.exe') 'enrollment targets the existing Gemini executable'
        Assert-Equal ($script:Calls[-1].Args -join '|') ("admin|mcp|--data-dir|" + (Get-PcagentConfig)['DATA_DIR'] + "|--public-url|https://node.tail.ts.net|" + $action) 'enrollment targets only existing Gemini store and HTTPS 443'
    }
    foreach ($action in @('approve','deny')) {
        [void](Invoke-PcagentMcpAdmin -Action $action -Id $id)
        Assert-Equal $script:Calls[-1].Args[-1] $id 'request id passed unchanged'
    }
    [void](Invoke-PcagentMcpAdmin -Action revoke -Id $gid)
    Assert-Equal $script:Calls[-1].Args[-1] $gid 'grant id passed unchanged'
    $count = $script:Calls.Count
    Assert-Throws { Invoke-PcagentMcpAdmin -Action revoke -Id $id } 'wrong id kind'
    Assert-Throws { Invoke-PcagentMcpAdmin -Action approve -Id '--help' } 'invalid id'
    Assert-Throws { Invoke-PcagentMcpAdmin -Action open -Id $id } 'unexpected id'
    Assert-Throws { Invoke-PcagentMcpAdmin -Action list -Origin 'https://override.invalid' } 'invalid origin'
    foreach ($action in @('list','open','close')) {
        Assert-Throws { Invoke-PcagentMcpAdmin -Action $action -Origin 'https://node.tail.ts.net:8443' } 'no GUI management of the distinct Devin origin'
    }
    Assert-Equal $script:Calls.Count $count 'invalid admin input never dispatched'
    $script:AdminExit = 1
    Assert-Throws { Invoke-PcagentMcpAdmin -Action list } 'native failure'
    $script:AdminExit = 0
    $script:AdminOutput = '{}'
    Assert-Throws { Invoke-PcagentMcpAdmin -Action list } 'invalid list shape'

    # Two synthetic targets. The distinct instance is verified by process
    # arguments, listener ownership, dedicated discovery and store mode.
    $devExe = Join-Path $root 'pcagent-devin-files.exe'
    $devData = Join-Path $root '専用 data'
    $devOrigin = 'https://devin.tail.ts.net:8443'
    $devArgs = @($devExe,'serve','--listen','127.0.0.1:19888','--data-dir',$devData,
        '--mcp-public-url',$devOrigin,'--mcp-devin-files','--mcp-protect-dir',(Get-PcagentConfig)['DATA_DIR'])
    $baseDevinCommand = Join-NativeArguments $devArgs
    $script:MockDevin = [pscustomobject]@{ Name='pcagent-devin-files.exe'; ProcessId=567; ExecutablePath=$devExe;
        CommandLine=$baseDevinCommand; CreationDate=[datetime]'2026-12-20T01:02:03' }
    $script:MockListenerOwner = 567
    $script:MockDevMetadata = [pscustomobject]@{ issuer=$devOrigin; authorization_endpoint="$devOrigin/oauth/authorize";
        token_endpoint="$devOrigin/oauth/token"; token_endpoint_auth_methods_supported=@('none') }
    function Get-NetTCPConnection {
        [CmdletBinding()] param($LocalAddress,$LocalPort,$State)
        if ($LocalAddress -ceq '127.0.0.1' -and $LocalPort -eq 19888 -and $State -ceq 'Listen') {
            return [pscustomobject]@{ OwningProcess=$script:MockListenerOwner }
        }
    }
    function Get-CimInstance {
        [CmdletBinding()] param($ClassName,$Filter,$Property)
        if ($ClassName -ceq 'Win32_Process' -and $Filter -in @("Name = 'pcagent-devin-files.exe'",'ProcessId = 567')) { return $script:MockDevin }
    }
    function Get-PcagentDevinLocalMetadata { param($Binding); return $script:MockDevMetadata }
    $script:MachineURL = 'https://node.tail.ts.net/'
    $target = @(Get-PcagentDevinTargets)
    Assert-Equal $target.Count 1 'select one verified dedicated instance'
    $target = $target[0]
    Assert-Equal $target.Origin $devOrigin 'origin copied from selected dedicated process, not inferred 443'
    Assert-Equal $target.DataDir $devData 'quoted local data path preserved'
    $shortArgs = $devArgs.Clone()
    $shortArgs[0] = 'pcagent-devin-files.exe'
    $script:MockDevin.CommandLine = Join-NativeArguments $shortArgs
    $shortTarget = @(Get-PcagentDevinTargets)
    Assert-Equal $shortTarget.Count 1 'normal Windows basename argv0 accepted with independently verified image and PID'
    Assert-Equal (Test-PcagentSameDevinBinding $target $shortTarget[0]) $true 'basename still binds the same exact process, origin and private store'
    $otherArgs = $devArgs.Clone()
    $otherArgs[0] = Join-Path (Join-Path $root 'different') 'pcagent-devin-files.exe'
    $script:MockDevin.CommandLine = Join-NativeArguments $otherArgs
    Assert-Equal @(Get-PcagentDevinTargets).Count 0 'a supplied full image path must match the observed image'
    foreach ($bad in @(
        ($baseDevinCommand + ' --listen 127.0.0.1:19999'),
        ($baseDevinCommand -replace '127\.0\.0\.1:19888','0.0.0.0:19888'),
        ($baseDevinCommand -replace ' --mcp-devin-files',''),
        ($baseDevinCommand -replace ' --mcp-devin-files',' --mcp-devin-files=false'),
        ($baseDevinCommand -replace [regex]::Escape($devOrigin),'http://devin.tail.ts.net:8443'),
        ($baseDevinCommand + ' unexpected positional')
    )) {
        $script:MockDevin.CommandLine = $bad
        Assert-Equal @(Get-PcagentDevinTargets).Count 0 'unsafe or ambiguous process not selectable'
    }
    $script:MockDevin.CommandLine = $baseDevinCommand
    $script:MockListenerOwner = 568
    Assert-Equal @(Get-PcagentDevinTargets).Count 0 'wrong listener PID not selectable'
    $script:MockListenerOwner = 567
    $script:MockDevMetadata | Add-Member -NotePropertyName registration_endpoint -NotePropertyValue "$devOrigin/oauth/register"
    Assert-Equal @(Get-PcagentDevinTargets).Count 0 'listener advertising dynamic registration is not Devin files mode'
    $script:MockDevMetadata.PSObject.Properties.Remove('registration_endpoint')
    $script:AdminOutput = '{"mode":"devin-files","origin":"' + $devOrigin + '","client_id":"cli_' + ('c' * 43) + '","accepting":false,"enrollment":"closed"}'
    $status = Confirm-PcagentDevinTarget -Target $target
    Assert-Equal $status.accepting $false 'verified dedicated status'
    Assert-Equal $script:Calls[-1].Path (Get-ExePath 'pcagent.exe') 'only shipped native admin executed'
    Assert-Equal ($script:Calls[-1].Args -join '|') ("admin|mcp|--data-dir|$devData|--public-url|$devOrigin|--require-mode|devin-files|status") 'dedicated mode required within transaction'
    $fields = Get-PcagentDevinSetupFields -Target $target -ClientId $status.client_id
    Assert-Equal $fields.ServerUrl "$devOrigin/mcp" 'standalone Server URL uses exact dedicated origin'
    Assert-Equal $fields.ClientId $status.client_id 'standalone exposes only the public client ID'
    Assert-Equal $fields.Scopes 'mcp:read mcp:write' 'standalone consent retains existing allowed scopes'
    Assert-Equal @($fields.PSObject.Properties).Count 4 'no secret or manifest embedded in standalone setup fields'
    $script:MockDevin.CreationDate = $script:MockDevin.CreationDate.AddSeconds(1)
    $count = $script:Calls.Count
    Assert-Throws { Confirm-PcagentDevinTarget -Target $target } 'replacement process requires explicit selection'
    Assert-Equal $script:Calls.Count $count 'changed target does not invoke even status against the old store'


    Write-Host 'MCP GUI common-function tests passed'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
