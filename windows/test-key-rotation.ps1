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

    # Real first-run and rotation with a legacy settings file and no local
    # copy of the previous credential, as in an existing Drive-only setup.
    $script:LayoutRoot = Join-Path $root 'layout'
    function Get-ScriptRoot { return $script:LayoutRoot }
    [void](New-Item -ItemType Directory -Path $script:LayoutRoot)
    $settings = Get-SettingsPath
    $layoutListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $layoutListener.Start()
    try { $layoutPort = $layoutListener.LocalEndpoint.Port } finally { $layoutListener.Stop() }
    [IO.File]::WriteAllLines($settings, [string[]]@('INSTALL_DIR=.','DATA_DIR=data','KEY_DIR=keys','KEY_FOLDER=drive',"LISTEN=127.0.0.1:$layoutPort"))
    $layout = Get-PcagentConfig
    $vm = Join-Path $script:LayoutRoot 'vm-keys'
    $manage = Join-Path $script:LayoutRoot 'keys'
    $assertNames = @('client.key','client.pub','token')
    Assert-True ($layout.VM_KEYS_DIR -eq $vm -and -not (Test-Path -LiteralPath $vm)) 'legacy config default is lazy'
    $settingsHash = (Get-FileHash -LiteralPath $settings).Hash
    $date = (Get-Date).AddDays(2).ToString('yyyy-MM-dd')
    $init = Invoke-InitializePcagentInternal -Config $layout -Expires $date
    Assert-True $init.Ok ('first run: ' + $init.Message)
    Assert-True (@(Get-ChildItem -LiteralPath $vm -Force).Count -eq 3) 'first run contains exactly three distribution files'
    foreach ($name in $assertNames) { Assert-True (Test-Path -LiteralPath (Join-Path $vm $name) -PathType Leaf) "first run file $name" }
    Assert-True (@(Get-ChildItem -LiteralPath $manage -Force).Count -eq 1) 'first run management contains metadata only'
    $idA = (Read-KeyInfo)['CREDENTIAL_ID']
    $drive = $layout.KEY_FOLDER
    # Reproduce the b650 first-run state: credentials are registered, but
    # the configured import folder has not been created/copied yet.
    Assert-True (-not (Test-Path -LiteralPath $drive)) 'first run does not populate import folder'
    $initialStore = (Get-FileHash -LiteralPath (Join-Path $layout.DATA_DIR 'credentials.json')).Hash
    $missingStatus = Get-PcagentLinkStatus
    Assert-True ($missingStatus.State -eq 'warning' -and $missingStatus.Missing) 'missing KEY_FOLDER is warning even with a valid local credential'
    Assert-True ($missingStatus.Message.Contains($drive) -and $missingStatus.Message.Contains($vm) -and $missingStatus.Message.Contains('保存・リンク')) 'missing-folder warning gives copy source, destination and next action'
    Assert-True ((Get-FileHash -LiteralPath (Join-Path $layout.DATA_DIR 'credentials.json')).Hash -eq $initialStore) 'missing-folder check is read only'
    Assert-True (Test-PcagentSameFolder 'drive' $drive) 'relative vs absolute'
    Assert-True (Test-PcagentSameFolder '.\drive\' ($drive.ToUpperInvariant())) 'dot, trailing slash and case'
    Assert-True (-not (Test-PcagentSameFolder '' '')) 'two empty paths are not equal'
    Assert-True (-not (Test-PcagentSameFolder '' $drive)) 'empty vs existing path'
    Assert-True (-not (Test-PcagentSameFolder 'C:drive' $drive)) 'drive-relative path is ambiguous'
    Assert-True (-not (Test-PcagentSameFolder 'different-folder' $drive)) 'different folder'
    $relativeSnapshot = $layout.Clone()
    $relativeSnapshot.KEY_FOLDER = '.\drive\'
    Assert-True (Test-PcagentRotationTarget -Config $layout -RotationConfig $relativeSnapshot) 'rotation folder comparison uses same normalization'
    $relativeSnapshot.KEY_FOLDER = 'different-folder'
    Assert-True (-not (Test-PcagentRotationTarget -Config $layout -RotationConfig $relativeSnapshot)) 'rotation rejects different folder'
    [void](New-Item -ItemType Directory -Path $drive)
    foreach ($name in $assertNames) { Move-Item -LiteralPath (Join-Path $vm $name) -Destination (Join-Path $drive $name) }
    Remove-Item -LiteralPath $vm
    Assert-True ((Get-PcagentLinkStatus).State -eq 'matched') 'copy into actual import folder resolves first-run warning'
    # Test the real status and relink shortcut, not just the helper.
    $originalSettings = [IO.File]::ReadAllBytes($settings)
    $infoPath = Get-KeyInfoPath
    $originalInfo = [IO.File]::ReadAllBytes($infoPath)
    try {
        $settingsLines = [IO.File]::ReadAllLines($settings)
        $settingsLines = @($settingsLines | ForEach-Object { if ($_ -match '^KEY_FOLDER=') { 'KEY_FOLDER=.\drive\' } else { $_ } })
        [IO.File]::WriteAllLines($settings, [string[]]$settingsLines)
        [IO.File]::WriteAllLines($infoPath, [string[]]@("CREDENTIAL_ID=$idA","EXPIRES=$date",'LINK_FOLDER=drive'))
        Assert-True ((Get-PcagentLinkStatus).State -eq 'matched') 'relative metadata and absolute runtime path with trailing separator match'
        $same = Invoke-PcagentFolderRelink -Folder $drive -ExpiresDate $date -CommonPath 'unused' -ExpectedId $idA
        Assert-True ($same.Ok -and $same.Message.Contains('再起動なし')) 'auto relink accepts equivalent path and takes no-restart shortcut'
        [IO.File]::WriteAllLines($infoPath, [string[]]@("CREDENTIAL_ID=$idA","EXPIRES=$date",'LINK_FOLDER='))
        Assert-True ((Get-PcagentLinkStatus).State -eq 'changed') 'empty LINK_FOLDER cannot match even with correct credentials'
        $adopt = Invoke-PcagentFolderRelink -Folder $drive -ExpiresDate $date -CommonPath 'unused' -ExpectedId $idA
        Assert-True ($adopt.Ok -and $adopt.Message.Contains('再起動なし') -and (Get-PcagentLinkStatus).State -eq 'matched') 'missing metadata is adopted without restart'
        Assert-True ((Get-FileHash -LiteralPath (Join-Path $layout.DATA_DIR 'credentials.json')).Hash -eq $initialStore) 'path spelling and adoption do not change credentials'
    } finally {
        [IO.File]::WriteAllBytes($settings, $originalSettings)
        [IO.File]::WriteAllBytes($infoPath, $originalInfo)
    }
    Write-Host 'Relative/absolute path, first-run missing folder and empty LINK_FOLDER tests passed'
    $metadataHash = (Get-FileHash -LiteralPath (Get-KeyInfoPath)).Hash
    Assert-True (-not (Get-PcagentIsFirstRun)) 'existing Drive-only installation not first run'
    [void](Get-PcagentConfig)
    Assert-True (-not (Test-Path -LiteralPath $vm) -and (Get-FileHash -LiteralPath (Get-KeyInfoPath)).Hash -eq $metadataHash -and (Get-FileHash -LiteralPath $settings).Hash -eq $settingsHash) 'read-only upgrade preserves existing metadata and settings'
    $layoutProc = Start-Process -FilePath $agent -ArgumentList (Join-NativeArguments @('serve','--data-dir',$layout.DATA_DIR,'--listen',$layout.LISTEN,'--install-dir',$layout.INSTALL_DIR)) -PassThru -WindowStyle Hidden
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        do {
            $ready = Test-PcagentHttpAlive -Listen $layout.LISTEN
            if ($ready) { break }
            Start-Sleep -Milliseconds 200
        } while ([DateTime]::UtcNow -lt $deadline)
        Assert-True $ready 'layout server ready'
        function Get-PcagentProcessRunning { return $true }
        Assert-True (Test-PcagentDriveKey -Config $layout -ExpectedKeyId $idA).Verified 'existing Drive key authenticates'
        $rotation = Update-PcagentKey -NewExpiresDate $date
        Assert-True $rotation.Ok ('rotate Drive-only: ' + $rotation.Message)
        $idB = $rotation.NewCredentialId
        Assert-True ($rotation.OldCredentialId -eq $idA -and $idA -ne $idB) 'rotation preserves old identity'
        Assert-True (Test-PcagentDriveKey -Config $layout -ExpectedKeyId $idA).Verified 'old Drive key still valid before revoke'
        Assert-True ((Get-PcagentLinkStatus).State -eq 'pending') 'auto-link suspended while local rotation pending'
        Assert-True ((Get-PcagentPendingRotation).OldId -eq $idA) 'pending rotation can resume after GUI restart'
        Assert-True (Test-PcagentKeyConnection -KeyDirectory $vm -Config $layout -ExpectedKeyId $idB).Verified 'new VM bundle authenticates'
        Assert-True (@(Get-ChildItem -LiteralPath $manage -Force).Count -eq 2 -and @(Get-ChildItem -LiteralPath $vm -Force).Count -eq 3) 'management metadata, pending rotation and complete VM bundle'
        foreach ($name in $assertNames) { Copy-Item -LiteralPath (Join-Path $vm $name) -Destination (Join-Path $drive $name) -Force }
        Assert-True (Test-PcagentDriveKey -Config $layout -ExpectedKeyId $idB).Verified 'copied new Drive bundle authenticates'
        Assert-True (Revoke-PcagentOldKey -OldKeyId $idA -NewKeyId $idB -Config $layout -RotationConfig $rotation.RotationConfig).Ok 'revoke old test key'
        $hashes = @{}
        foreach ($name in $assertNames) { $hashes[$name] = (Get-FileHash -LiteralPath (Join-Path $vm $name)).Hash }
        $rotation2 = Update-PcagentKey -NewExpiresDate $date
        Assert-True $rotation2.Ok ('rotate existing bundle: ' + $rotation2.Message)
        $idC = $rotation2.NewCredentialId
        $backup = Join-Path $manage '.old'
        foreach ($name in $assertNames) {
            Assert-True ((Get-FileHash -LiteralPath (Join-Path $backup $name)).Hash -eq $hashes[$name]) "previous bundle backed up: $name"
        }
        Assert-True (Test-PcagentDriveKey -Config $layout -ExpectedKeyId $idB).Verified 'previous Drive key stays valid'
        Assert-True (Test-PcagentKeyConnection -KeyDirectory $vm -Config $layout -ExpectedKeyId $idC).Verified 'second VM bundle authenticates'
        foreach ($name in $assertNames) { Copy-Item -LiteralPath (Join-Path $vm $name) -Destination (Join-Path $drive $name) -Force }
        Assert-True (Revoke-PcagentOldKey -OldKeyId $idB -NewKeyId $idC -Config $layout -RotationConfig $rotation2.RotationConfig).Ok 'revoke backed-up key'
        Assert-True (-not (Test-Path -LiteralPath $backup) -and @(Get-ChildItem -LiteralPath $manage -Force).Count -eq 1) 'backup removed only after revoke'
        Assert-True (Test-PcagentDriveKey -Config $layout -ExpectedKeyId $idC).Verified 'latest Drive key valid'
        Set-PcagentConfigFile -Config $layout
        Assert-True ((Get-PcagentConfig).VM_KEYS_DIR -eq $vm) 'default survives settings roundtrip'
        $layout.VM_KEYS_DIR = Join-Path $script:LayoutRoot 'custom vm keys'
        Set-PcagentConfigFile -Config $layout
        Assert-True ((Get-PcagentConfig).VM_KEYS_DIR -eq $layout.VM_KEYS_DIR) 'custom path survives settings roundtrip'
        $overlap = $layout.Clone()
        $overlap.VM_KEYS_DIR = $manage
        $rejected = $false
        try { Assert-PcagentVmLayout -Config $overlap } catch { $rejected = $true }
        Assert-True $rejected 'reject overlapping directories'
        Write-Host 'VM key layout, legacy upgrade, real rotation and backup cleanup passed'

        # Simulate another PC updating only the two shared Drive files.
        $savedC = Join-Path $root 'saved-C'
        [void](New-Item -ItemType Directory -Path $savedC)
        foreach ($name in @('client.key','token')) { Copy-Item -LiteralPath (Join-Path $drive $name) -Destination $savedC }
        $other = Join-Path $root 'other-PC'
        $nextExpiry = [DateTime]::UtcNow.AddDays(3).ToString('yyyy-MM-ddTHH:mm:ssZ')
        [void](Run-Checked $ctl @('gen-key','--out',$other,'--expires',$nextExpiry))
        $credPath = Join-Path $layout.DATA_DIR 'credentials.json'
        $beforeMix = (Get-FileHash -LiteralPath $credPath).Hash
        Copy-Item -LiteralPath (Join-Path $other 'client.key') -Destination $drive -Force
        Assert-True ((Get-PcagentLinkStatus).State -eq 'warning') 'half-synced bundle rejected'
        Assert-True (-not (Invoke-PcagentFolderRelink -Folder $drive -ExpiresDate $date -CommonPath 'unused').Ok) 'mixed pair cannot switch'
        Assert-True ((Get-FileHash -LiteralPath $credPath).Hash -eq $beforeMix) 'mixed pair did not change credentials'
        Assert-True (Test-PcagentKeyConnection -KeyDirectory $savedC -Config $layout -ExpectedKeyId $idC).Verified 'old remains valid during sync'
        Copy-Item -LiteralPath (Join-Path $other 'token') -Destination $drive -Force
        Remove-Item -LiteralPath (Join-Path $drive 'client.pub')
        $candidate = Get-PcagentLinkStatus
        Assert-True ($candidate.State -eq 'changed') 'complete pair detected without public key'
        # Real isolated server; only lifecycle/Funnel entry points are mocked.
        $script:MockFunnel = 'on'
        $script:StopCount = 0
        $script:StartCount = 0
        function Get-PcagentRuntimeState { return [pscustomobject]@{Running=(-not $script:layoutProc.HasExited);Stopped=$script:layoutProc.HasExited} }
        function Get-TailscaleFunnelState { return $script:MockFunnel }
        function Invoke-PcagentStopProcess {
            param($CommonPath)
            Assert-True (-not (Test-PcagentKeyConnection -KeyDirectory $savedC -Config $layout -ExpectedKeyId $idC).Verified) 'old revoked before restart'
            $script:layoutProc.Kill()
            [void]$script:layoutProc.WaitForExit(5000)
            $script:layoutProc.Dispose()
            $script:MockFunnel = 'off'
            $script:StopCount++
            return [pscustomobject]@{Ok=$true}
        }
        function Start-PcagentServer {
            param([switch]$KeepFunnelOff)
            if ($KeepFunnelOff) {
                Assert-True ($script:MockFunnel -eq 'off') 'local-only restart first'
                $script:layoutProc = Start-Process -FilePath $agent -ArgumentList (Join-NativeArguments @('serve','--data-dir',$layout.DATA_DIR,'--listen',$layout.LISTEN,'--install-dir',$layout.INSTALL_DIR)) -PassThru -WindowStyle Hidden
                $deadline = [DateTime]::UtcNow.AddSeconds(15)
                do {
                    if (Test-PcagentHttpAlive -Listen $layout.LISTEN) { $script:StartCount++; return [pscustomobject]@{Ok=$true} }
                    Start-Sleep -Milliseconds 200
                } while ([DateTime]::UtcNow -lt $deadline)
                return [pscustomobject]@{Ok=$false}
            }
            Assert-True (Test-PcagentKeyConnection -KeyDirectory $drive -Config $layout -ExpectedKeyId $candidate.KeyId).Verified 'new key verified before publication'
            $script:MockFunnel = 'on'
            return [pscustomobject]@{Ok=$true}
        }
        $linked = Invoke-PcagentFolderRelink -Folder $drive -ExpiresDate $date -CommonPath 'mock' -ExpectedId $candidate.KeyId
        Assert-True $linked.Ok ('same folder relink: ' + $linked.Message)
        Assert-True ($script:StopCount -eq 1 -and $script:StartCount -eq 1 -and $script:MockFunnel -eq 'on') 'one restart restores publication'
        Assert-True ((Read-KeyInfo)['CREDENTIAL_ID'] -eq $candidate.KeyId -and (Get-PcagentLinkStatus).State -eq 'matched') 'metadata and link updated'
        Assert-True (-not (Test-PcagentKeyConnection -KeyDirectory $savedC -Config $layout -ExpectedKeyId $idC).Verified) 'old stays revoked after restart'
        Assert-True (Test-PcagentKeyConnection -KeyDirectory $drive -Config $layout -ExpectedKeyId $candidate.KeyId).Verified 'new authenticates after restart'
        $newHash = (Get-FileHash -LiteralPath $credPath).Hash
        Assert-True (Invoke-PcagentFolderRelink -Folder $drive -ExpiresDate $date -CommonPath 'mock').Ok 'same key idempotent'
        Assert-True ($script:StopCount -eq 1 -and (Get-FileHash -LiteralPath $credPath).Hash -eq $newHash) 'same key not renewed or restarted'
        $missing = Join-Path $root 'missing-folder'
        $settingsBefore = (Get-FileHash -LiteralPath $settings).Hash
        Assert-True (-not (Invoke-PcagentFolderRelink -Folder $missing -ExpiresDate $date -CommonPath 'mock').Ok) 'missing folder rejected'
        Assert-True ((Get-FileHash -LiteralPath $settings).Hash -eq $settingsBefore) 'failed link leaves configured path'
        foreach ($name in @('client.key','token')) { Copy-Item -LiteralPath (Join-Path $savedC $name) -Destination $drive -Force }
        Assert-True ((Get-PcagentLinkStatus).State -eq 'warning') 'revoked bundle cannot be reimported'
        Write-Host 'Drive relink, mixed pair rejection, old-key revocation and real restart passed'

    } finally {
        if ($layoutProc) {
            try { if (-not $layoutProc.HasExited) { $layoutProc.Kill(); [void]$layoutProc.WaitForExit(5000) } }
            finally { $layoutProc.Dispose() }
        }
    }
} finally {
    if ($proc) {
        try { if (-not $proc.HasExited) { $proc.Kill(); [void]$proc.WaitForExit(5000) } } finally { $proc.Dispose() }
    }
    $env:USERPROFILE = $originalProfile
    $env:PCCTL_KEY_FILE = $originalKey
    $env:PCCTL_TOKEN_FILE = $originalToken
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
