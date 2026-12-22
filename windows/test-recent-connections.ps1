# Synthetic audit log only. Never read or modify a real installation.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
function Assert-True($Condition, [string]$Name) {
    if (-not $Condition) { throw "FAILED: $Name" }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('pcagent-recent-' + [guid]::NewGuid().ToString('N'))
function Get-PcagentConfig { return @{ DATA_DIR = $root } }
& {
    function Get-CimInstance {
        param($ClassName,$Filter,$Property,[int]$OperationTimeoutSec,$ErrorAction)
        Assert-True ($ClassName -ceq 'Win32_Process' -and $Filter -like '*pcagent-devin-files.exe*' -and $OperationTimeoutSec -eq 2) 'history-only Windows lookup uses bounded targeted CIM'
        return @([pscustomobject]@{ProcessId=1},[pscustomobject]@{ProcessId=2})
    }
    function Get-PcagentConfig { throw 'ambiguous history must not resolve configuration or probe candidates' }
    Assert-True (@(Get-PcagentDevinTargets -SingleCandidate).Count -eq 0) 'multiple raw candidates fail before contacting a listener'
}
$script:historyTargets = @()
function Get-PcagentDevinTargets {
    param([switch]$SingleCandidate)
    if (-not $SingleCandidate) { throw 'history must not invoke unrestricted target discovery' }
    $script:historyTargets
}
$script:fixtureClient = 'cli_' + ('C' * 43)
$script:fixtureGrant = 'grant_' + ('G' * 43)
function New-DevinAuditRow([string]$Time,[string]$Path,[string]$Result='ok',[string]$Grant=$script:fixtureGrant) {
    $row = @{time=$Time; method='MCP'; path=$Path; result=$Result; client_id=$script:fixtureClient; grant_id=$Grant}
    if ($Path -eq 'token') {
        $row.method='OAUTH'; $row.event=$Path; $row.request_id='req_' + ('R' * 43)
    } elseif ($Path -like 'mcp_*' -or $Path -in @('authorization_metadata','callback_redirect')) {
        $row.event=$Path; $row.request_id=''
    } else {
        # These optional fields resemble server operation audit records. None
        # besides the event time and a hardcoded label is shown in the GUI.
        $row.host='internal-fixture.example.invalid'; $row.remote_addr='192.0.2.39:1234'; $row.client_ip='192.0.2.39'
        $row.server_id='0123456789abcdef0123456789abcdef'
    }
    return ($row | ConvertTo-Json -Compress)
}
function New-AuditRow([string]$Time, [string]$IP, [string]$Result = '', [string]$Method = 'POST') {
    return (@{ time=$Time; client_ip=$IP; key_id='synthetic'; method=$Method; path='/v1/status'; result=$Result } | ConvertTo-Json -Compress)
}
try {
    [void](New-Item -ItemType Directory -Path $root)
    $path = Join-Path $root 'audit.jsonl'
    $now = [DateTimeOffset]::Parse('2026-12-06T12:00:00Z')
    Assert-True ((@(Get-PcagentConnections -Now $now) -join '') -match 'ありません') 'missing log'
    $lines = @(
        (New-AuditRow '2026-12-06T11:59:59Z' '2001:db8:abcd:1234:5678:9abc:def0:1234'),
        (New-AuditRow '2026-12-06T11:59:58Z' '192.0.2.2'),
        (New-AuditRow '2026-12-06T20:59:57+09:00' '192.0.2.3'),
        (New-AuditRow '2026-12-06T11:59:56Z' '192.0.2.4'),
        (New-AuditRow '2026-12-06T11:59:55Z' '192.0.2.5'),
        (New-AuditRow '2026-12-06T11:59:54Z' '192.0.2.6'),
        (New-AuditRow '2026-12-06T11:59:00Z' '2001:0db8:abcd:1234:5678:9abc:def0:1234'),
        (New-AuditRow '2026-12-06T11:59:01Z' '::ffff:192.0.2.2'),
        (New-AuditRow '2026-12-06T12:00:00Z' '192.0.2.99' 'reject:missing_auth'),
        (New-AuditRow '2026-12-06T12:00:00Z' '192.0.2.98' 'succeeded' 'EXEC'),
        (New-AuditRow '2026-12-06T11:54:59Z' '192.0.2.97'),
        (New-AuditRow '2026-12-06T12:00:01Z' '192.0.2.96'),
        (New-AuditRow 'bad-time' '192.0.2.95'),
        (New-AuditRow '2026-12-06T12:00:00Z' 'not-an-ip'),
        '{"time":"2026-12-06T12:00:00Z","client_ip":"192.0.2.94","method":"POST","result":""}',
        '{partial'
    )
    [IO.File]::WriteAllLines($path, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    $actual = @(Get-PcagentConnections -Now $now)
    Assert-True ($actual.Count -eq 5) 'max five distinct recent IPs'
    $want = @('2001:db8:abcd:1234:5678:9abc:def0:1234','192.0.2.2','192.0.2.3','192.0.2.4','192.0.2.5')
    for ($i=0; $i -lt $want.Count; $i++) {
        Assert-True ($actual[$i].EndsWith('  ' + $want[$i])) "chronological order $i"
    }
    Assert-True ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -eq $hash) 'audit unchanged'
    Assert-True ((@(Get-PcagentConnections -Now ($now.AddMinutes(6))) -join '') -match 'ありません') 'aged entries disappear'
    $legacy = '{"time":"2026-12-06T11:55:00Z","remote_addr":"[2001:db8::42]:12345","method":"GET","key_id":"synthetic","result":""}'
    [IO.File]::WriteAllText($path, $legacy)
    $actual = @(Get-PcagentConnections -Now $now)
    Assert-True ($actual.Count -eq 1 -and $actual[0].EndsWith('  2001:db8::42')) 'legacy IPv6 and cutoff boundary'
    $mcpRows = @(
        $legacy,
        '{"time":"2026-12-06T11:59:59Z","client_ip":"192.0.2.20","method":"MCP","path":"pc_status","result":"accepted","grant_id":"grant_test","client_id":"cli_test"}',
        '{"time":"2026-12-06T12:00:00Z","client_ip":"192.0.2.21","method":"MCP","path":"mcp_tools_call","result":"accepted","grant_id":"grant_test","client_id":"cli_test"}',
        '{"time":"2026-12-06T12:00:00Z","client_ip":"192.0.2.22","method":"MCP","path":"pc_read","result":"reject:invalid_arguments","grant_id":"grant_test","client_id":"cli_test"}',
        '{"time":"2026-12-06T12:00:00Z","client_ip":"192.0.2.23","method":"EXEC","path":"pc_exec","result":"succeeded","grant_id":"grant_test","client_id":"cli_test"}'
    )
    [IO.File]::WriteAllLines($path,[string[]]$mcpRows)
    $actual = @(Get-PcagentConnections -Now $now)
    Assert-True ($actual.Count -eq 2 -and $actual[0].EndsWith('  192.0.2.20') -and $actual[1].EndsWith('  2001:db8::42')) 'MCP and REST share recent list; rejected and protocol-only events excluded'
    $dedicated = Join-Path $root 'dedicated'
    [void](New-Item -ItemType Directory -Path $dedicated)
    $separate = Join-Path $dedicated 'audit.jsonl'
    $conflicting = Join-Path $root 'ambiguous'
    [void](New-Item -ItemType Directory -Path $conflicting)
    $validTarget = [pscustomobject]@{DataDir=$dedicated}
    Assert-True ((@(Get-PcagentDevinHistory -Now $now) -join '') -match '確認できません') 'missing verified Devin target'
    $script:historyTargets = @($validTarget)
    Assert-True ((@(Get-PcagentDevinHistory -Now $now) -join '') -match 'ありません') 'verified target with missing audit'
    $devinRows = @(
        (New-DevinAuditRow '2026-12-06T11:58:00.999123456Z' 'token' 'code_exchanged'),
        (New-DevinAuditRow '2026-12-06T11:59:17Z' 'mcp_initialize'),
        (New-DevinAuditRow '2026-12-06T11:59:30Z' 'mcp_tools_list'),
        (New-DevinAuditRow '2026-12-06T11:59:31Z' 'mcp_tools_list'),
        (New-DevinAuditRow '2026-12-06T11:59:32Z' 'pc_ls' 'accepted'),
        (New-DevinAuditRow '2026-12-06T11:59:33Z' 'pc_read'),
        (New-DevinAuditRow '2026-12-06T11:59:43Z' 'pc_delete'),
        (New-DevinAuditRow '2026-12-06T11:59:44Z' 'pc_write' 'error:bad_path'),
        (New-DevinAuditRow '2026-12-06T11:59:45Z' 'pc_write' 'accepted'),
        (New-DevinAuditRow '2026-12-06T11:59:46Z' 'mcp_tools_call' 'accepted'),
        (New-DevinAuditRow '2026-12-06T11:59:47Z' 'authorization_metadata'),
        (New-DevinAuditRow '2026-12-06T11:59:48Z' 'callback_redirect' 'approve'),
        (New-DevinAuditRow '2026-12-06T11:59:49Z' 'mcp_tools_call' 'rejected'),
        (New-DevinAuditRow '2026-12-06T11:59:50Z' 'token' 'pkce_rejected'),
        (New-DevinAuditRow '2026-12-06T11:59:51Z' 'mcp_tools_list' 'ok' 'bogus grant'),
        (New-DevinAuditRow '2026-12-06T11:54:59Z' 'pc_write' 'ok' ('grant_' + ('Z' * 43))),
        (New-DevinAuditRow '2026-12-06T12:00:01Z' 'pc_write' 'ok' ('grant_' + ('Z' * 43))),
        (New-DevinAuditRow 'not-a-timestamp' 'pc_write')
    )
    # A valid JSON line without its final newline could be a partial concurrent
    # append. A record shaped like a file result in the primary log is not Devin.
    $unfinished = New-DevinAuditRow '2026-12-06T11:59:59Z' 'pc_write'
    $lf = [string][char]10
    $fixture = '{broken' + $lf + ('X' * 262144) + $lf + ($devinRows -join $lf) + $lf + $unfinished
    [IO.File]::WriteAllText($separate,$fixture)
    [IO.File]::AppendAllText($path,[Environment]::NewLine+$unfinished+[Environment]::NewLine)
    $devinHash = (Get-FileHash -LiteralPath $separate -Algorithm SHA256).Hash
    $actual = @(Get-PcagentDevinHistory -Now $now)
    Assert-True ($actual.Count -eq 3) 'dedicated history shows independent OAuth, MCP and file successes'
    Assert-True ($actual[0].EndsWith('  ファイル読込成功') -and $actual[1].EndsWith('  MCP ツール一覧') -and $actual[2].EndsWith('  OAuth 認証成立')) 'newest by class; transport/admission is not completed file I/O'
    Assert-True ($actual[1].StartsWith($now.AddSeconds(-29).ToLocalTime().ToString('HH:mm:ss'))) 'repeated MCP requests dedupe by newest timestamp'
    Assert-True (($actual -join '') -notmatch 'cli_|grant_|req_|192\.0\.2|invalid|bad_path') 'history never renders identity, address or arbitrary audit fields'
    Assert-True ((Get-FileHash -LiteralPath $separate -Algorithm SHA256).Hash -eq $devinHash) 'dedicated audit unchanged'
    Assert-True (((Get-PcagentDevinHistory -Now ($now.AddMinutes(6))) -join '') -match 'ありません') 'dedicated rows expire'
    # A genuine recent event exists ahead of the bounded suffix. Do not
    # claim the complete five-minute period was empty when it was not read.
    $unobserved = (New-DevinAuditRow '2026-12-06T11:59:55Z' 'pc_write') + $lf + ('X' * 262144) + $lf
    [IO.File]::WriteAllText($separate,$unobserved)
    $partial = (Get-PcagentDevinHistory -Now $now) -join ''
    Assert-True ($partial -match 'ログの一部' -and $partial -notmatch '直近5分の記録はありません|ファイル書込成功') 'empty bounded suffix is not an empty time window'
    $script:historyTargets = @($validTarget,[pscustomobject]@{DataDir=$conflicting})
    Assert-True ((@(Get-PcagentDevinHistory -Now $now) -join '') -match '確認できません') 'ambiguous targets fail closed'
    $script:historyTargets = @([pscustomobject]@{DataDir=$root})
    Assert-True ((@(Get-PcagentDevinHistory -Now $now) -join '') -match '確認できません') 'primary audit does not impersonate Devin'
    $script:historyTargets = @($validTarget)
    $more = @(foreach ($letter in @('a','A','b','B','c','C')) { New-DevinAuditRow '2026-12-06T11:55:00Z' 'pc_write' 'ok' ('grant_' + ($letter * 43)) })
    [IO.File]::WriteAllLines($separate,[string[]]$more)
    Assert-True (@(Get-PcagentDevinHistory -Now $now).Count -eq 5) 'cutoff inclusive; max five distinct case-sensitive grants'
    # Synthetic previous-now vs real-now adjustment for snapshot proof.
    [IO.File]::WriteAllLines($separate,[string[]]@(New-DevinAuditRow ([DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o')) 'mcp_tools_call'))
    function Get-PcagentRuntimeState { return [pscustomobject]@{ Stopped = $true } }
    function Get-TailscaleFunnelState { return 'off' }
    function Get-FunnelUrl { return '' }
    $stopped = Get-PcagentSnapshot
    Assert-True ($stopped.Connections[0] -match '停止中') 'stopped standard server still clears only its own list'
    Assert-True ($stopped.DevinConnections[0] -match 'MCP 接続確認') 'dedicated status remains independent of the stopped standard server'
    # Check the actual script's UI configuration without opening WinForms.
    $gui = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'pcagent-gui.ps1'))
    Assert-True ($gui -match '(?m)^\$txtConnections\.WordWrap = \$true\s*$') 'word wrap enabled'
    Assert-True ($gui -match '(?m)^\$txtConnections\.ScrollBars = ''Vertical''\s*$') 'vertical scrolling only'
    Write-Host 'Recent connection tests passed'
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}


# Construct the actual GUI controls without displaying a window or running
# startup, server actions, or the status polling timer.
$guiRoot = $PSScriptRoot
$guiPath = Join-Path $guiRoot 'pcagent-gui.ps1'
$gui = [IO.File]::ReadAllText($guiPath)
Assert-True ($gui -notmatch '\$messages\b|Add-StatusLine') 'obsolete log removed'
$prefixEnd = $gui.IndexOf('# ================================================================ 起動')
Assert-True ($prefixEnd -gt 0) 'GUI startup boundary'
$prefix = $gui.Substring(0, $prefixEnd)
$prefix = $prefix -replace '(?m)^\. \(Join-Path \$PSScriptRoot ''pcagent-common\.ps1''\)\s*$', ''
$prefix = $prefix.Replace('$PSScriptRoot', '$guiRoot')
$fakeFolder = Join-Path $guiRoot 'test-drive'
function Get-PcagentConfig {
    return @{ KEY_FOLDER=$fakeFolder; VM_KEYS_DIR=(Join-Path $guiRoot 'vm-keys'); INSTALL_DIR=$guiRoot }
}
function Read-KeyInfo { return @{ CREDENTIAL_ID='synthetic'; EXPIRES='2027-12-06' } }
$form = $null
try {
    . ([scriptblock]::Create($prefix))
    Assert-True ($lblMcp.Text -like 'Gemini MCP:*') 'main status remains Google/Gemini only'
    # Exercise both real main buttons at small window and larger fonts.
    & {
        function Show-McpDialog { $script:menuProvider = 'Gemini' }
        function Show-DevinMcpTargetPicker { $script:menuProvider = 'Devin' }
        $size = $form.ClientSize
        $font = $form.Font
        $form.Show()
        $buttonClick = [System.Windows.Forms.Button].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
        try {
            foreach ($percent in @(100,125,150)) {
                $scaled = New-Object System.Drawing.Font($font.FontFamily,([float]($font.Size * $percent / 100)))
                try {
                    $form.Font = $scaled
                    $form.ClientSize = New-Object System.Drawing.Size(350,235)
                    $form.AutoScrollPosition = New-Object System.Drawing.Point(0,0)
                    [System.Windows.Forms.Application]::DoEvents()
                    $viewport = $form.RectangleToScreen($form.ClientRectangle)
                    foreach ($button in @($btnDevinMcp,$btnGeminiMcp)) {
                        $box = $button.RectangleToScreen($button.ClientRectangle)
                        Assert-True ($viewport.Contains($box) -and $button.Width -ge $button.PreferredSize.Width -and $button.TabStop -and $button.CanSelect) "main MCP entry is fully in view at $percent%"
                    }
                    $btnDevinMcp.Select()
                    Assert-True ($form.ActiveControl -eq $btnDevinMcp -or $btnDevinMcp.Focused) "main Devin entry is focusable at $percent%"
                    Assert-True ($form.SelectNextControl($btnDevinMcp,$true,$true,$true,$true)) "main MCP entries support tab at $percent%"
                    [void]$buttonClick.Invoke($btnDevinMcp,@([EventArgs]::Empty))
                    Assert-True ($script:menuProvider -ceq 'Devin') 'direct Devin button opens the distinct target picker'
                    [void]$buttonClick.Invoke($btnGeminiMcp,@([EventArgs]::Empty))
                    Assert-True ($script:menuProvider -ceq 'Gemini') 'direct Gemini button stays on existing dialog'
                    $history = [pscustomobject]@{ DevinConnections=@('12:00:01  MCP 接続確認','12:00:00  OAuth 認証成立'); Connections=@('停止中') }
                    Update-ConnectionHistoryView $history
                    Assert-True ($txtConnections.Lines[0] -ceq 'Devin' -and $txtConnections.Lines[3] -ceq '' -and
                        $txtConnections.Lines[4] -ceq 'Gemini / 標準接続' -and $txtConnections.Lines[5] -ceq '停止中') 'separate provider headings and records'
                    $form.ScrollControlIntoView($txtConnections)
                    [void]$txtConnections.Focus()
                    [System.Windows.Forms.Application]::DoEvents()
                    $visible = $form.RectangleToScreen($form.ClientRectangle)
                    $rect = $txtConnections.RectangleToScreen($txtConnections.ClientRectangle)
                    Assert-True ($visible.Contains($rect) -and $txtConnections.CanSelect -and $txtConnections.ReadOnly) "history reachable and in bounds at $percent%"
                    $txtConnections.SelectionStart = 12
                    $txtConnections.SelectionLength = 3
                    Update-ConnectionHistoryView $history
                    Assert-True ($txtConnections.SelectionStart -eq 12 -and $txtConnections.SelectionLength -eq 3) 'unchanged poll preserves history scroll/selection'
                } finally { $form.Font = $font; $scaled.Dispose() }
            }
        } finally { $form.ClientSize = $size; $form.Hide() }
    }

    Assert-True ($form.AutoScroll -and $form.FormBorderStyle -eq 'Sizable') 'resize and scrolling preserved'
    Assert-True ($form.ClientSize.Height -le ($lblStatus.Bottom + 10) -and $form.ClientSize.Height -lt 716) 'compact initial viewport and scrollable footer'
    Assert-True ($lblStatus.Height -eq (2 * $lblStatus.Font.Height + 2) -and $lblStatus.AutoEllipsis) 'bounded two-line status'
    Assert-True ($lblStatus.Top -ge $lblInstallDir.Bottom) 'status below last settings row'
    $snapshot = [pscustomobject]@{ ServerId=''; Url=''; Funnel='on'; Connections=@(); Mcp=$null
        Runtime=[pscustomobject]@{ Stopped=$true; Running=$false; ProcessIds=@(); Port='closed' } }
    Update-StatusView $snapshot
    Assert-True ($btnStart.Enabled -and $btnStart.Text -eq '起動' -and $btnStop.Enabled -and $btnStop.Text -eq '公開解除' -and $btnStop.Tag -eq 'unpublish') 'residual route offers start or unpublish'
    # Dispatch the actual displayed button's Click without showing the form.
    & {
        function Request-ServerAction($Action) { $script:guiClickedAction = $Action }
        $script:guiClickedAction = ''
        $click = [System.Windows.Forms.Button].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
        [void]$click.Invoke($btnStop, @([EventArgs]::Empty))
        Assert-True ($script:guiClickedAction -eq 'unpublish') 'stale route button dispatches only unpublish'
    }
    $snapshot.Funnel = 'off'
    Update-StatusView $snapshot
    Assert-True ($btnStart.Enabled -and -not $btnStop.Enabled -and $btnStop.Text -eq '停止' -and $btnStop.Tag -eq 'stop') 'clean stop offers start only'
    $snapshot.Runtime.Stopped = $false
    $snapshot.Runtime.Running = $true
    Update-StatusView $snapshot
    Assert-True ($btnStart.Enabled -and $btnStart.Text -eq '起動' -and $btnStop.Enabled) 'local-only server offers publish or stop'
    $snapshot.Funnel = 'on'
    Update-StatusView $snapshot
    Assert-True (-not $btnStart.Enabled -and $btnStart.Text -eq '起動' -and $btnStop.Enabled) 'healthy server offers stop only'
    Set-Status 'previous message'
    Set-Status ('latest' + [Environment]::NewLine + 'detail')
    Assert-True ($lblStatus.Text -match 'latest detail$' -and $lblStatus.Text -notmatch 'previous message|[\r\n]') 'latest status replaces prior entry'
    $matched = [pscustomobject]@{ State='matched'; Missing=$false }
    Update-CopyLinkHint $matched
    Assert-True ($lblLinkState.Text -eq '') 'matched saved folder hides indicator'
    $txtKeyFolder.Text = Join-Path $guiRoot 'other-folder'
    Assert-True ($lblLinkState.Text -match '未保存') 'typing another folder shows indicator'
    $txtKeyFolder.Text = $fakeFolder + '\'
    Assert-True ($lblLinkState.Text -eq '') 'equivalent path hides indicator'
    Update-CopyLinkHint ([pscustomobject]@{ State='warning'; Missing=$true })
    Assert-True ($lblLinkState.Text -match '未リンク') 'unmatched periodic status shows indicator'
    Update-CopyLinkHint $null
    Assert-True ($lblLinkState.Text -match '確認中') 'unknown status is not treated as matched'
    Update-CopyLinkHint $matched
    Assert-True ($lblLinkState.Text -eq '') 'matched refresh clears indicator'
    Show-Toast 'コピーしました'
    Assert-True ($null -ne $script:ToastLabel -and $script:ToastTimer.Interval -eq 1800) 'copy toast preserved'
    Close-Toast
    Assert-True ($null -eq $script:ToastLabel -and $null -eq $script:ToastTimer) 'toast cleanup preserved'
    Write-Host 'Compact GUI layout, link indicator, status replacement and copy toast tests passed'

    # Exercise the actual dialog refresh and button state, without displaying
    # a window or invoking a real admin command, server, or Funnel.
    $mcpTestDir = Join-Path ([IO.Path]::GetTempPath()) ('pcagent-first-enrollment-' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($mcpTestDir)
    $mcpTestForm = New-Object System.Windows.Forms.Form
    try {
        $script:McpTestOrigin = 'https://node.tail.ts.net'
        $script:McpMachineOrigin = $script:McpTestOrigin
        $script:McpTestCalls = @()
        $script:McpTestListFails = $false
        $script:McpTestOutput = '[]'
        function Get-PcagentConfig { return @{ DATA_DIR=$mcpTestDir; MCP_ENABLED='true'; KEY_FOLDER=$fakeFolder } }
        # Exercise the real Invoke-PcagentMcpAdmin and JSON conversion.
        # Only the native executable is mocked.
        function Invoke-Captured {
            param($FilePath,$ArgumentList,$TimeoutMs,[switch]$Utf8Output)
            $action = $ArgumentList[6]
            $script:McpTestCalls += $action
            if ([IO.Path]::GetFileName($FilePath) -cne 'pcagent.exe' -or $ArgumentList[3] -cne $mcpTestDir -or $ArgumentList[5] -cne $script:McpTestOrigin) { throw 'wrong executable, store, or origin' }
            if ($action -eq 'list' -and $script:McpTestListFails) { return [pscustomobject]@{ ExitCode=1; Output=''; Error='synthetic store unavailable' } }
            if ($action -eq 'list') { return [pscustomobject]@{ ExitCode=0; Output=$script:McpTestOutput; Error='' } }
            if ($action -eq 'open') { return [pscustomobject]@{ ExitCode=0; Output='registration open'; Error='' } }
            throw 'unexpected action'
        }
        function Get-FunnelUrl { param([switch]$Actual); return $script:McpMachineOrigin + '/' }
        function Get-PcagentMcpView { param($Config,$Runtime,$Origin); return $script:LastSnapshot.Mcp }
        $script:Worker = $null
        $script:PendingAction = ''
        $script:LastSnapshot = [pscustomobject]@{ Mcp=[pscustomobject]@{ State='on'; Origin=$script:McpTestOrigin } }
        $d = [pscustomobject]@{ Form=$mcpTestForm; DataDir=$mcpTestDir; Origin=$script:McpTestOrigin; Configured=$true; Busy=$false; ListValid=$false;
            EnabledBox=(New-Object System.Windows.Forms.CheckBox); List=(New-Object System.Windows.Forms.ListView);
            Runtime=(New-Object System.Windows.Forms.Label); Detail=(New-Object System.Windows.Forms.TextBox); Status=(New-Object System.Windows.Forms.Label);
            Apply=(New-Object System.Windows.Forms.Button); Open=(New-Object System.Windows.Forms.Button); CloseEnrollment=(New-Object System.Windows.Forms.Button);
            Approve=(New-Object System.Windows.Forms.Button); Deny=(New-Object System.Windows.Forms.Button); Revoke=(New-Object System.Windows.Forms.Button); Refresh=(New-Object System.Windows.Forms.Button) }
        foreach ($control in @($d.EnabledBox,$d.List,$d.Runtime,$d.Detail,$d.Status,$d.Apply,$d.Open,$d.CloseEnrollment,$d.Approve,$d.Deny,$d.Revoke,$d.Refresh)) { $mcpTestForm.Controls.Add($control) }
        $script:McpDialog = $d
        $d.EnabledBox.Checked = $true
        $d.Status.Text = '連携ストアは未作成です。'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $mcpTestDir 'oauth.json'))) 'first enrollment no visible store'
        Refresh-McpDialog
        Assert-True ($d.ListValid -and $d.Open.Enabled -and $d.List.Items.Count -eq 0) 'healthy MCP and successful empty list enable first enrollment'
        Assert-True (($script:McpTestCalls -join ',') -eq 'list') 'first refresh actually verifies list'
        Assert-True ($d.Status.Text -notmatch '未作成') 'no misleading missing store status'
        Assert-True (-not $d.Approve.Enabled -and -not $d.Deny.Enabled -and -not $d.Revoke.Enabled) 'empty list cannot approve deny or revoke'
        Invoke-McpDialogAction 'open'
        Assert-True (($script:McpTestCalls -join ',') -eq 'list,open,list') 'first enrollment uses existing local admin command'
        Assert-True ($d.Status.Text -match 'Gemini.+5分間' -and $d.Status.Text.Contains('Devin の受付は変わりません')) 'first enrollment confirms exact scope'
        $script:McpMachineOrigin = 'https://node.tail.ts.net:8443'
        $script:LastSnapshot.Mcp = [pscustomobject]@{ State='unknown'; Origin=$script:McpMachineOrigin }
        $callsBeforeDrift = $script:McpTestCalls.Count
        Invoke-McpDialogAction 'open'
        Assert-True ($script:McpTestCalls.Count -eq $callsBeforeDrift -and -not $d.Open.Enabled -and $d.Status.Text -match '^確認失敗:') 'stale Gemini action cannot open a distinct listener'
        $script:McpMachineOrigin = $script:McpTestOrigin
        $script:LastSnapshot.Mcp = [pscustomobject]@{ State='on'; Origin=$script:McpTestOrigin }
        $script:McpTestListFails = $true
        Refresh-McpDialog
        Assert-True (-not $d.ListValid -and -not $d.Open.Enabled -and -not $d.CloseEnrollment.Enabled -and $d.Status.Text -match '^確認失敗:') 'missing or corrupt store error fails closed'
        $script:McpTestListFails = $false
        Refresh-McpDialog
        Assert-True ($d.ListValid -and $d.Open.Enabled) 'successful retry restores enrollment'
        $rid = 'req_' + ('a' * 43)
        $gid = 'grant_' + ('b' * 43)
        $script:McpTestOutput = '[{"request_id":"' + $rid + '","decision":"","client_id":"test","expires":"2027-01-01"}]'
        Refresh-McpDialog
        Assert-True ($d.ListValid -and $d.List.Items.Count -eq 1 -and $d.List.Items[0].Tag.request_id -ceq $rid) 'one pending request survives real parsing'
        $script:McpTestOutput = '[{"request_id":"' + $rid + '"},{"grant_id":"' + $gid + '","revoked":"false"}]'
        Refresh-McpDialog
        Assert-True ($d.ListValid -and $d.List.Items.Count -eq 2 -and $d.List.Items[1].Tag.grant_id -ceq $gid) 'multiple real rows preserved'
        foreach ($badList in @('[[]]','[null]','[{}]',('[{"grant_id":"' + $gid + '"},{}]'))) {
            $script:McpTestOutput = $badList
            Refresh-McpDialog
            Assert-True (-not $d.ListValid -and -not $d.Open.Enabled -and $d.List.Items.Count -eq 0) 'malformed list is not a successful empty list'
        }
        $script:McpTestOutput = '[]'
        Refresh-McpDialog
        Assert-True ($d.ListValid -and $d.Open.Enabled -and $d.List.Items.Count -eq 0) 'zero rows after nonempty list'
        foreach ($state in @('stopped','off','unknown')) {
            $script:LastSnapshot.Mcp.State = $state
            $count = $script:McpTestCalls.Count
            Refresh-McpDialog
            Assert-True (-not $d.ListValid -and -not $d.Open.Enabled -and $script:McpTestCalls.Count -eq $count) "no store and $state remain disabled"
        }
        $script:LastSnapshot.Mcp.State = 'on'
        $script:LastSnapshot.Mcp.Origin = 'https://other.tail.ts.net'
        Refresh-McpDialog
        Assert-True (-not $d.ListValid -and -not $d.Open.Enabled -and $d.Status.Text -match '^確認失敗:') 'different origin fails closed'
        $script:LastSnapshot.Mcp.Origin = $script:McpTestOrigin
        $script:LastSnapshot.Mcp.State = 'stopped'
        [IO.File]::WriteAllText((Join-Path $mcpTestDir 'oauth.json'),'test-only marker')
        Refresh-McpDialog
        Assert-True ($d.ListValid -and -not $d.Open.Enabled -and $d.CloseEnrollment.Enabled) 'existing store remains manageable offline'
        Write-Host 'MCP first enrollment dialog and fail-closed regression tests passed'
    } finally {
        $script:McpDialog = $null
        $mcpTestForm.Dispose()
        Remove-Item -LiteralPath $mcpTestDir -Recurse -Force
    }

    # Real WinForms controls and events; all enrollment data, native calls, and
    # the local owner-consent decision are synthetic. No browser or live service.
    $target = [pscustomobject]@{ Origin='https://devin.example.invalid:8443'; Listen='127.0.0.1:19888'; ProcessId=567; DataDir=$mcpTestDir }
    $script:DevInspectorFails = $false
    $script:DevCalls = @()
    $script:DevRows = @()
    $script:DevClient = ''
    $script:DevPermit = $false
    $script:DevConsent = ''
    $script:DevAccept = $false
    $script:DevAtCapacity = $false
    $script:DevCopiedField = ''
    function Set-McpGuiClipboard { param($Value); $script:DevCopiedField = $Value }
    function Confirm-PcagentDevinTarget {
        param($Target)
        if ($script:DevInspectorFails) { throw 'synthetic target changed' }
        $policy = if (-not $script:DevAccept) { 'closed' } elseif ($script:DevAtCapacity) { 'full' } else { 'accepting' }
        [pscustomobject]@{mode='devin-files';origin=$Target.Origin;client_id=$script:DevClient;accepting=($policy -ceq 'accepting');enrollment=$policy}
    }
    function Invoke-PcagentDevinStoreAdmin {
        param([string]$Action,$Target,[string]$Id)
        if ($Target -ne $target) { throw 'unexpected target' }
        if ($Action -eq 'list') { return $script:DevRows }
        $script:DevCalls += $Action + ':' + $Id
        if ($Action -eq 'provision-devin-files') { $script:DevClient = 'cli_' + ('d' * 43) }
        if ($Action -eq 'open') { $script:DevAccept = $true }
        if ($Action -eq 'close') { $script:DevAccept = $false }
    }
    function Confirm-McpDialogMessage {
        param($Owner,$Message,$Title)
        $script:DevConsent = $Message
        return $script:DevPermit
    }
    foreach ($count in @(0,1,2)) {
        $fixtureTargets = if ($count -eq 0) { @() } elseif ($count -eq 1) { @($target) } else {
            @($target,[pscustomobject]@{ Origin='https://other.example.invalid:8443'; Listen='127.0.0.1:19889' })
        }
        $picker = New-DevinTargetPickerControls -Targets @($fixtureTargets)
        try {
            $picker.Layout.Form.ClientSize = New-Object System.Drawing.Size(350,235)
            $picker.Layout.Form.Show()
            [System.Windows.Forms.Application]::DoEvents()
            if ($count -eq 0) {
                Assert-True ($picker.List.Items.Count -eq 0 -and -not $picker.Choose.Enabled) 'no verified target cannot proceed'
            } elseif ($count -eq 1) {
                Assert-True ($picker.List.SelectedItem.Target -eq $target -and $picker.Choose.Enabled) 'single target is visibly selected but requires Next'
            } else {
                Assert-True ($picker.List.SelectedIndex -eq -1 -and -not $picker.Choose.Enabled) 'ambiguous targets require explicit choice'
                $picker.List.SelectedIndex = 1
                Assert-True ($picker.Choose.Enabled -and $picker.List.SelectedItem.Target.Origin -ceq 'https://other.example.invalid:8443') 'explicit second target is preserved'
            }
            $picker.Layout.Scroll.ScrollControlIntoView($picker.Close)
            $vp = $picker.Layout.Scroll.RectangleToScreen($picker.Layout.Scroll.ClientRectangle)
            Assert-True ($vp.Contains($picker.Close.RectangleToScreen($picker.Close.ClientRectangle)) -and $picker.Close.CanSelect) 'picker can always be dismissed at small size'
        } finally { $picker.Layout.Form.Dispose() }
    }

    $handler = [System.Windows.Forms.Button].GetMethod('OnClick', [Reflection.BindingFlags]'NonPublic,Instance')
    $de = New-McpDialogControls -Origin $target.Origin -DataDir $target.DataDir -DevinTarget $target
    try {
        $script:McpDialog = $de
        $de.Form.Show()
        [System.Windows.Forms.Application]::DoEvents()
        Refresh-McpDialog
        Assert-True ($de.Provision.Enabled -and -not $de.Open.Enabled -and -not $de.CopyClient.Enabled -and -not $de.Approve.Enabled -and $de.NextAction.Text -match '次は 1') 'verified Devin initial setup is gated and shows the next step'
        [void]$handler.Invoke($de.Provision,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls.Count -eq 0) 'client creation still needs explicit confirmation'
        $script:DevPermit = $true
        [void]$handler.Invoke($de.Provision,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls[-1] -ceq 'provision-devin-files:' -and $de.Open.Enabled -and $de.CopyClient.Enabled) 'client created in selected Devin instance'
        Assert-True ($de.ScopeNote.Text -match 'Transport: HTTP / Authentication: OAuth / Access: Personal' -and $de.ScopeNote.Text -match 'Client Secret は空欄' -and $de.ScopeNote.Text -match '個人用項目がある場合は編集' -and $de.ScopeNote.Text -match '接続試験がプラグイン') 'standalone workflow separates existing Personal edit from old test plugin and new setup'
        Assert-True ($de.NextAction.Text -match '次は 2') 'ready identity leads to saving Devin configuration'
        [void]$handler.Invoke($de.CopyUrl,@([EventArgs]::Empty))
        Assert-True ($script:DevCopiedField -ceq "$($target.Origin)/mcp") 'standalone URL button copies only the exact endpoint'
        [void]$handler.Invoke($de.CopyClient,@([EventArgs]::Empty))
        Assert-True ($script:DevCopiedField -ceq $script:DevClient -and $de.ClientId.Text -ceq $script:DevClient) 'standalone Client ID is selectable and copied without a manifest or secret'
        [void]$handler.Invoke($de.Open,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls[-1] -ceq 'open:' -and $de.Runtime.Text -match '受付中' -and $de.NextAction.Text -match '次は 3.*Connect') 'actual Devin button opens only its dedicated fixture and prompts Connect'
        $script:DevAtCapacity = $true
        [void]$handler.Invoke($de.Open,@([EventArgs]::Empty))
        Assert-True ($de.Runtime.Text -match '上限' -and $de.Status.Text -match '要求しました' -and $de.Status.Text -notmatch '5分間受け付けます' -and $de.NextAction.Text -match '受付枠が上限') 'completed open command does not falsely show accepting when at capacity'
        $script:DevAtCapacity = $false
        $reqId = 'req_' + ('q' * 43)
        $script:DevRows = @([pscustomobject]@{ request_id=$reqId; client_id=$script:DevClient;
            redirect_uri='https://api.devin.ai/mcp/oauth/callback'; scope='mcp:read mcp:write'; capability='file operations only'; expiry='' })
        Refresh-McpDialog
        $de.List.Items[0].Selected = $true
        Update-McpDialogButtons
        Assert-True ($de.NextAction.Text -match '次は 4.*Request ID') 'pending request tells the owner to compare the browser ID'
        $script:DevPermit = $false
        $count = $script:DevCalls.Count
        [void]$handler.Invoke($de.Approve,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls.Count -eq $count -and $script:DevConsent.Contains($reqId) -and $script:DevConsent.Contains($target.Origin) -and $script:DevConsent.Contains('mcp:read mcp:write')) 'approval shows exact target, ID and scope and does not run without confirmed consent'
        $script:DevPermit = $true
        [void]$handler.Invoke($de.Approve,@([EventArgs]::Empty))
        [void]$handler.Invoke($de.Deny,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls[-2] -ceq "approve:$reqId" -and $script:DevCalls[-1] -ceq "deny:$reqId") 'approve and deny dispatch only the selected synthetic ID'
        $script:DevRows[0] | Add-Member -NotePropertyName decision -NotePropertyValue 'approve'
        Refresh-McpDialog
        Assert-True ($de.NextAction.Text -match 'このPCでは承認済み' -and $de.NextAction.Text -match 'Devinで接続が完了したか確認') 'local approval does not claim remote connection'
        $grantId = 'grant_' + ('g' * 43)
        $script:DevRows = @([pscustomobject]@{ grant_id=$grantId; revoked='false' })
        Refresh-McpDialog
        Assert-True ($de.Runtime.Text -match '受付中' -and $de.NextAction.Text -match 'このPCに承認済み' -and
            $de.NextAction.Text -match 'Devin側の接続状態を確認' -and $de.NextAction.Text -notmatch '^次は 3') 'issued grant remains locally authorized even with enrollment still open'
        $de.List.Items[0].Selected = $true
        Update-McpDialogButtons
        [void]$handler.Invoke($de.Revoke,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls[-1] -ceq "revoke:$grantId") 'revoke routes the selected synthetic grant'
        [void]$handler.Invoke($de.CloseEnrollment,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls[-1] -ceq 'close:' -and $de.Runtime.Text -match '受付停止中') 'close affects only new Devin enrollment'
        $script:DevInspectorFails = $true
        $count = $script:DevCalls.Count
        [void]$handler.Invoke($de.Open,@([EventArgs]::Empty))
        Assert-True ($script:DevCalls.Count -eq $count -and -not $de.Open.Enabled -and $de.Status.Text -match '^確認失敗:' -and $de.NextAction.Text -match '選び直してください') 'stale target cannot mutate and directs user to reselect'
    } finally {
        $script:McpDialog = $null
        $de.Form.Dispose()
    }

    # Exercise the real layout on Windows using constrained windows and
    # DPI-equivalent font scaling. Do not change runner OS DPI settings.
    foreach ($provider in @('Gemini','Devin')) {
        foreach ($percent in @(100,125,150)) {
            $selected = if ($provider -ceq 'Devin') { $target } else { $null }
            $layout = New-McpDialogControls -Origin 'https://fixture.example.invalid' -DataDir $fakeFolder -DevinTarget $selected
            $scaled = New-Object System.Drawing.Font($layout.Form.Font.FontFamily,([float]($layout.Form.Font.Size * $percent / 100)))
            try {
                $layout.Form.Font = $scaled
                $layout.Form.ClientSize = New-Object System.Drawing.Size(350,235)
                foreach ($control in @($layout.Provision,$layout.CopyUrl,$layout.CopyClient,$layout.Apply,$layout.Open,$layout.CloseEnrollment,$layout.Refresh,$layout.Approve,$layout.Deny,$layout.Revoke,$layout.Close)) {
                    if ($control) { $control.Enabled = $true }
                }
                $layout.Form.Show()
                [System.Windows.Forms.Application]::DoEvents()
                $panel = $layout.Layout.Scroll
                Assert-True ($panel.VerticalScroll.Visible -and -not $panel.HorizontalScroll.Visible) "$provider $percent percent wraps controls without horizontal clipping"
                foreach ($control in @($layout.Provision,$layout.CopyUrl,$layout.CopyClient,$layout.Apply,$layout.Open,$layout.CloseEnrollment,$layout.Refresh,$layout.Approve,$layout.Deny,$layout.Revoke,$layout.Close)) {
                    if (-not $control) { continue }
                    $panel.ScrollControlIntoView($control)
                    [System.Windows.Forms.Application]::DoEvents()
                    $viewport = $panel.RectangleToScreen($panel.ClientRectangle)
                    $box = $control.RectangleToScreen($control.ClientRectangle)
                    Assert-True ($viewport.Contains($box) -and $control.TabStop -and $control.CanSelect -and $control.Text) "$provider $percent percent button is fully scroll-reachable: $($control.Text)"
                }
                $layout.Open.Select()
                Assert-True ($layout.Form.ActiveControl -eq $layout.Open -or $layout.Open.Focused) "$provider $percent percent enrollment is focusable"
                Assert-True ($layout.Form.SelectNextControl($layout.Open,$true,$true,$true,$true)) "$provider $percent percent keyboard traversal"
            } finally {
                $layout.Form.Dispose()
                $scaled.Dispose()
            }
        }
    }
    Write-Host 'MCP Devin managed actions, target drift, small-window layout and tab traversal passed'


} finally {
    if ($form) {
        Close-Toast
        $statusTip.Dispose()
        $form.Dispose()
    }
}
