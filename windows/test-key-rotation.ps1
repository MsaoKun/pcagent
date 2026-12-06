# Uses only disposable local files and a dynamically allocated loopback port.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')
function Assert-True($Condition, [string]$Name) {
    if (-not $Condition) { throw "FAILED: $Name" }
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('pcagent rotation ' + [guid]::NewGuid().ToString('N'))
$proc = $null
$originalProfile = $env:USERPROFILE
$originalKey = $env:PCCTL_KEY_FILE
$originalToken = $env:PCCTL_TOKEN_FILE
$profile = Join-Path $root 'caller-profile'
$script:TestBin = Join-Path $root 'bin'
function Get-ExePath { param([string]$Name); return (Join-Path $script:TestBin $Name) }
function Run-Checked([string]$Exe, [string[]]$Arguments) {
    $x = Invoke-Captured -FilePath $Exe -ArgumentList $Arguments -TimeoutMs 30000
    if ($x.ExitCode -ne 0) { throw "Failed native command: $([IO.Path]::GetFileName($Exe)) ($($x.ExitCode))" }
    return $x.Output
}

try {
    [void](New-Item -ItemType Directory -Path $script:TestBin -Force)
    $agent = Get-ExePath 'pcagent.exe'
    $ctl = Get-ExePath 'pcctl.exe'
    go build -o $agent ./cmd/pcagent
    if ($LASTEXITCODE -ne 0) { throw 'agent build failed' }
    go build -o $ctl ./cmd/pcctl
    if ($LASTEXITCODE -ne 0) { throw 'ctl build failed' }
    $data = Join-Path $root 'nondefault-data'
    $defaultData = Join-Path $script:TestBin 'data'
    $old = Join-Path $root 'old-test-key'
    $new = Join-Path $root 'new-test-key'
    $profileConfig = Join-Path $profile '.config\pcctl\config.json'
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $profileConfig) -Force)
    [IO.File]::WriteAllText($profileConfig, '{"url":"http://127.0.0.1:1","key_id":"sentinel"}')
    $before = (Get-FileHash -LiteralPath $profileConfig -Algorithm SHA256).Hash
    $env:USERPROFILE = $profile
    $env:PCCTL_KEY_FILE = 'sentinel-key-path'
    $env:PCCTL_TOKEN_FILE = 'sentinel-token-path'

    $expires = [DateTime]::UtcNow.AddDays(1).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $ids = @()
    foreach ($dir in @($old,$new)) {
        [void](Run-Checked $ctl @('gen-key','--out',$dir))
        $raw = Run-Checked $agent @('admin','add-key','--data-dir',$data,'--pub-key',(Join-Path $dir 'client.pub'),'--token-file',(Join-Path $dir 'token'),'--expires',$expires)
        $ids += ($raw | ConvertFrom-Json).credential_id
    }
    # A sentinel copy of old credential in the default store proves revoke
    # does not silently use the executable's default data directory.
    [void](Run-Checked $agent @('admin','add-key','--data-dir',$defaultData,'--pub-key',(Join-Path $old 'client.pub'),'--token-file',(Join-Path $old 'token'),'--expires',$expires))
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    $cfg = @{ DATA_DIR = $data; KEY_DIR = $old; VM_KEYS_DIR = (Join-Path $root 'vm-keys'); KEY_FOLDER = $new; LISTEN = "127.0.0.1:$port" }
    $snapshot = $cfg.Clone()
    $argsForServer = @('serve','--data-dir',$data,'--listen',$cfg.LISTEN,'--install-dir',$script:TestBin)
    $proc = Start-Process -FilePath $agent -ArgumentList (Join-NativeArguments $argsForServer) -PassThru -WindowStyle Hidden
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    do {
        $alive = Test-PcagentHttpAlive -Listen $cfg.LISTEN
        if ($alive) { break }
        Start-Sleep -Milliseconds 200
    } while ([DateTime]::UtcNow -lt $deadline)
    Assert-True $alive 'server ready'
    Assert-True (Test-PcagentConnectionWithTmpKey -TmpDir $old -Config $cfg -ExpectedKeyId $ids[0]).Ok 'old key works'
    Assert-True (Test-PcagentDriveKey -Config $cfg -ExpectedKeyId $ids[1]).Verified 'Drive uses configured port'
    Assert-True (-not (Test-PcagentDriveKey -Config $cfg -ExpectedKeyId $ids[0]).Verified) 'wrong expected key rejected'
    $changed = $cfg.Clone()
    $changed.DATA_DIR = $defaultData
    Assert-True (-not (Revoke-PcagentOldKey -OldKeyId $ids[0] -NewKeyId $ids[1] -Config $changed -RotationConfig $snapshot).Ok) 'changed store rejected'
    Assert-True (-not (Revoke-PcagentOldKey -OldKeyId $ids[1] -NewKeyId $ids[1] -Config $cfg -RotationConfig $snapshot).Ok) 'same key rejected'
    Assert-True (Revoke-PcagentOldKey -OldKeyId $ids[0] -NewKeyId $ids[1] -Config $cfg -RotationConfig $snapshot).Ok 'old revoked in configured store'
    Assert-True (-not (Test-PcagentConnectionWithTmpKey -TmpDir $old -Config $cfg -ExpectedKeyId $ids[0]).Ok) 'old denied'
    Assert-True (Test-PcagentDriveKey -Config $cfg -ExpectedKeyId $ids[1]).Verified 'new still accepted'
    $defaultList = Run-Checked $agent @('admin','list','--data-dir',$defaultData)
    Assert-True ($defaultList -match ("(?m)^" + [regex]::Escape($ids[0]) + "\s+enabled\b")) 'default store untouched'
    Assert-True ((Get-FileHash -LiteralPath $profileConfig -Algorithm SHA256).Hash -eq $before) 'caller config unchanged'
    Assert-True ($env:USERPROFILE -eq $profile -and $env:PCCTL_KEY_FILE -eq 'sentinel-key-path' -and $env:PCCTL_TOKEN_FILE -eq 'sentinel-token-path') 'caller environment unchanged'
    Assert-True (-not (Test-Path -LiteralPath ($profileConfig + '.bak-pcagent'))) 'no backup side effect'
    Write-Host 'Isolated key verification and targeted revocation passed'
} finally {
    if ($proc) {
        try { if (-not $proc.HasExited) { $proc.Kill(); [void]$proc.WaitForExit(5000) } } finally { $proc.Dispose() }
    }
    $env:USERPROFILE = $originalProfile
    $env:PCCTL_KEY_FILE = $originalKey
    $env:PCCTL_TOKEN_FILE = $originalToken
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
