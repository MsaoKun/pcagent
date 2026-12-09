# Synthetic audit log only. Never read or modify a real installation.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
function Assert-True($Condition, [string]$Name) {
    if (-not $Condition) { throw "FAILED: $Name" }
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('pcagent-recent-' + [guid]::NewGuid().ToString('N'))
function Get-PcagentConfig { return @{ DATA_DIR = $root } }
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
    function Get-PcagentRuntimeState { return [pscustomobject]@{ Stopped = $true } }
    function Get-TailscaleFunnelState { return 'off' }
    function Get-FunnelUrl { return '' }
    Assert-True ((Get-PcagentSnapshot).Connections[0] -match '停止中') 'stopped snapshot clears list'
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
    Assert-True ($form.AutoScroll -and $form.FormBorderStyle -eq 'Sizable') 'resize and scrolling preserved'
    Assert-True ($form.ClientSize.Height -eq ($lblStatus.Bottom + 10) -and $form.ClientSize.Height -lt 716) 'compact initial height and bottom margin'
    Assert-True ($lblStatus.Height -eq (2 * $lblStatus.Font.Height + 2) -and $lblStatus.AutoEllipsis) 'bounded two-line status'
    Assert-True ($lblStatus.Top -ge $lblInstallDir.Bottom) 'status below last settings row'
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
} finally {
    if ($form) {
        Close-Toast
        $statusTip.Dispose()
        $form.Dispose()
    }
}
