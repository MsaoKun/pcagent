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
    function Get-PcagentRuntimeState { return [pscustomobject]@{ Stopped = $true } }
    function Get-TailscaleFunnelState { return 'off' }
    function Get-FunnelUrl { return '' }
    Assert-True ((Get-PcagentSnapshot).Connections[0] -match '停止中') 'stopped snapshot clears list'
    # Check the actual script's UI configuration without opening WinForms.
    $gui = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'pcagent-gui.ps1'))
    Assert-True ($gui -match '(?m)^\$txtConnections\.WordWrap = \$true\s*$') 'word wrap enabled'
    Assert-True ($gui -match '(?m)^\$txtConnections\.ScrollBars = ''Vertical''\s*    Write-Host 'Recent connection tests passed'
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
) 'vertical scrolling only'
    Write-Host 'Recent connection tests passed'
} finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
