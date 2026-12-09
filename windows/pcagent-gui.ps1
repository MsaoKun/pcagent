# pcagent-gui.ps1
# pcagent の WinForms GUI（PowerShell 5.1、System.Windows.Forms のみ）
# 実行: pcagent-gui.cmd または powershell -STA -ExecutionPolicy Bypass -File pcagent-gui.ps1

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---------------------------------------------------------------- 状態
$script:Config = Get-PcagentConfig
$script:SavedKeyFolder = $script:Config['KEY_FOLDER']
$script:CurrentLinkStatus = $null
$script:KeyInfo = Read-KeyInfo
$script:LastNewKeyId = ''      # 「鍵を更新」で成功した新しいID（失効確認の対象）
$script:LastOldKeyId = ''      # 更新前の古いID
$script:RotationConfig = $null
$script:RevokeArmed = $false   # 「コピー完了・古い鍵を失効」が有効か
$script:Worker = $null
$script:PendingAction = ''
$script:LinkFolder = ''
$script:LinkExpiry = ''
$script:LinkLegacy = $false
$script:LinkExpected = ''
$script:LastLinkAttempt = ''
$script:LastLinkNotice = ''
$script:NextRefresh = [DateTime]::UtcNow
$script:CommonPath = Join-Path $PSScriptRoot 'pcagent-common.ps1'

# ---------------------------------------------------------------- ウィンドウ
$form = New-Object System.Windows.Forms.Form
$form.Text = 'pcagent'
$form.ClientSize = New-Object System.Drawing.Size(540, 716) # Temporary construction size; final height follows content.
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'Sizable'
$form.AutoScroll = $true
$form.MaximizeBox = $false

# アイコン（pcagent.ico があれば）。無くても動く。
$icoPath = Join-Path $PSScriptRoot 'pcagent.ico'
if (Test-Path -LiteralPath $icoPath) {
    try { $form.Icon = New-Object System.Drawing.Icon($icoPath) } catch { }
}

# ---- ヘルパー: ラベルと値行を作る
$script:rowY = 12
function Add-SectionLabel {
    param([string]$Text)
    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Text = $Text
    $lbl.Font = New-Object System.Drawing.Font('Yu Gothic UI', 10, [System.Drawing.FontStyle]::Bold)
    $lbl.AutoSize = $true
    $lbl.Location = New-Object System.Drawing.Point(12, $script:rowY)
    $form.Controls.Add($lbl)
    $script:rowY += 24
}
function Add-InfoRow {
    param([string]$Caption, [ref]$LabelControl)
    $cap = New-Object System.Windows.Forms.Label
    $cap.Text = $Caption
    $cap.AutoSize = $true
    $cap.Location = New-Object System.Drawing.Point(24, $script:rowY)
    $form.Controls.Add($cap)
    $val = New-Object System.Windows.Forms.Label
    $val.Text = ''
    $val.AutoSize = $true
    $val.MaximumSize = New-Object System.Drawing.Size(380, 0)
    $val.Location = New-Object System.Drawing.Point(150, $script:rowY)
    $form.Controls.Add($val)
    $LabelControl.Value = $val
    $script:rowY += 22
}
function Add-Spacer { param([int]$Height = 8) $script:rowY += $Height }

# ================================================================ 接続情報
Add-SectionLabel '接続情報'
$lblUrl = $null;      Add-InfoRow 'URL:'          ([ref]$lblUrl)
$lblKeyId = $null;    Add-InfoRow '鍵ID:'          ([ref]$lblKeyId)
$lblExpires = $null;  Add-InfoRow '期限:'          ([ref]$lblExpires)
$lblServer = $null;   Add-InfoRow 'サーバー状態:'  ([ref]$lblServer)
$lblFunnel = $null;   Add-InfoRow 'Funnel状態:'    ([ref]$lblFunnel)

$btnCopy = New-Object System.Windows.Forms.Button
$btnCopy.Text = 'AIに渡す情報をコピー'
$btnCopy.Location = New-Object System.Drawing.Point(24, $script:rowY)
$btnCopy.Size = New-Object System.Drawing.Size(220, 28)
$btnCopy.Add_Click({
    if (Test-ServerActionBusy) {
        Set-Status 'サーバー操作中です。鍵リンク・起動・停止の完了後にコピーしてください'
        return
    }
    try {
        $linkStatus = Get-PcagentLinkStatus
        Update-CopyLinkHint $linkStatus
        if ($linkStatus.State -ne 'matched') {
            Set-Status 'コピーできませんでした（鍵リンクを確認）'
            $detail = if ($linkStatus.Missing) { $linkStatus.Message } else { "$($linkStatus.Message)"+ "`r`n状態が一致していないためコピーできません。設定の「保存・リンク」を確認してください。" }
            [void][System.Windows.Forms.MessageBox]::Show($form, $detail, 'pcagent', 'OK', 'Warning')
            return
        }
        $text = Get-HandoffText
        [System.Windows.Forms.Clipboard]::SetText($text)
        Set-Status 'AI に渡す案内をコピーしました（鍵ファイル本体は vm-keys から Drive へ）'
        Show-Toast 'コピーしました'
    } catch {
        Set-Status "コピーに失敗しました: $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'pcagent', 'OK', 'Error')
    }
})
$form.Controls.Add($btnCopy)
$lblCopyLink = New-Object System.Windows.Forms.Label
$lblCopyLink.Text = '鍵フォルダ確認中…'
$lblCopyLink.Location = New-Object System.Drawing.Point(252, $script:rowY)
$lblCopyLink.Size = New-Object System.Drawing.Size(264, 28)
$lblCopyLink.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$lblCopyLink.ForeColor = [System.Drawing.Color]::DimGray
$form.Controls.Add($lblCopyLink)
$script:rowY += 36

# ================================================================ 最近の接続
Add-SectionLabel '最近の接続（最大5件）'
$lblConnHint = New-Object System.Windows.Forms.Label
$lblConnHint.Text = '直近5分の認証済みIP・最終時刻（接続中の保証なし）'
$lblConnHint.AutoSize = $true
$lblConnHint.MaximumSize = New-Object System.Drawing.Size(500, 0)
$lblConnHint.ForeColor = [System.Drawing.Color]::DimGray
$lblConnHint.Location = New-Object System.Drawing.Point(24, $script:rowY)
$form.Controls.Add($lblConnHint)
$script:rowY += 20

$txtConnections = New-Object System.Windows.Forms.TextBox
$txtConnections.Multiline = $true
$txtConnections.ReadOnly = $true
$txtConnections.ScrollBars = 'Vertical'
$txtConnections.WordWrap = $true
$txtConnections.BackColor = [System.Drawing.Color]::White
$txtConnections.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtConnections.Location = New-Object System.Drawing.Point(24, $script:rowY)
$txtConnections.Size = New-Object System.Drawing.Size(492, 80)
$form.Controls.Add($txtConnections)
$script:rowY += 88

# ================================================================ サーバー
Add-SectionLabel 'サーバー'
$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '起動'
$btnStart.Location = New-Object System.Drawing.Point(24, $script:rowY)
$btnStart.Size = New-Object System.Drawing.Size(100, 28)
$btnStart.Enabled = $false
$btnStart.Add_Click({ Request-ServerAction 'start' })
$form.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止'
$btnStop.Location = New-Object System.Drawing.Point(134, $script:rowY)
$btnStop.Size = New-Object System.Drawing.Size(100, 28)
$btnStop.Enabled = $true
$btnStop.Add_Click({ Request-ServerAction 'stop' })
$form.Controls.Add($btnStop)
$script:rowY += 36

# ================================================================ 鍵
Add-SectionLabel '鍵'
$lblKeyInfo = $null; Add-InfoRow '現在の鍵:' ([ref]$lblKeyInfo)

$lblExpiryCap = New-Object System.Windows.Forms.Label
$lblExpiryCap.Text = '新しい期限:'
$lblExpiryCap.AutoSize = $true
$lblExpiryCap.Location = New-Object System.Drawing.Point(24, $script:rowY)
$form.Controls.Add($lblExpiryCap)

$dtpExpiry = New-Object System.Windows.Forms.DateTimePicker
$dtpExpiry.Format = 'Custom'
$dtpExpiry.CustomFormat = 'yyyy-MM-dd'
$dtpExpiry.ShowUpDown = $true
$dtpExpiry.Value = (Get-Date).AddYears(1)
$dtpExpiry.Location = New-Object System.Drawing.Point(150, ($script:rowY - 3))
$dtpExpiry.Size = New-Object System.Drawing.Size(120, 24)
$form.Controls.Add($dtpExpiry)

$btnRotate = New-Object System.Windows.Forms.Button
$btnRotate.Text = '鍵を更新'
$btnRotate.Location = New-Object System.Drawing.Point(280, ($script:rowY - 3))
$btnRotate.Size = New-Object System.Drawing.Size(110, 26)
$btnRotate.Add_Click({
    if (Test-ServerActionBusy) { Set-Status 'サーバー操作中です'; return }
    if ($script:RevokeArmed) { Set-Status '前回の鍵更新の Drive コピー・失効確認を先に完了してください'; return }
    $btnRotate.Enabled = $false
    try {
        $dateStr = $dtpExpiry.Value.ToString('yyyy-MM-dd')
        Set-Status '鍵を更新しています…'
        $r = Update-PcagentKey -NewExpiresDate $dateStr
        if ($r.Ok) {
            $script:LastNewKeyId = $r.NewCredentialId
            $script:LastOldKeyId = $r.OldCredentialId
            $script:RotationConfig = $r.RotationConfig
            $script:RevokeArmed = $true
            $btnRevoke.Enabled = $true
            $script:KeyInfo = Read-KeyInfo
            Set-Status '鍵を更新しました。Drive へコピーしてください'
            Update-CopyLinkHint ([pscustomobject]@{ State = 'pending'; Missing = $false })
            [void][System.Windows.Forms.MessageBox]::Show($form, ($r.Message + [Environment]::NewLine + [Environment]::NewLine + $r.DriveCopyMessage), 'pcagent 鍵更新・コピー手順', 'OK', 'Information')
        } else {
            Set-Status "鍵の更新に失敗しました: $($r.Message)"
        }
    } catch {
        Set-Status "鍵の更新に失敗しました: $($_.Exception.Message)"
    } finally {
        $btnRotate.Enabled = $true
        Refresh-Status
    }
})
$form.Controls.Add($btnRotate)
$script:rowY += 32

$lblKeyState = New-Object System.Windows.Forms.Label
$lblKeyState.Text = ''
$lblKeyState.AutoSize = $true
$lblKeyState.ForeColor = [System.Drawing.Color]::DarkGreen
$lblKeyState.Location = New-Object System.Drawing.Point(24, $script:rowY)
$form.Controls.Add($lblKeyState)
$script:rowY += 24

$btnRevoke = New-Object System.Windows.Forms.Button
$btnRevoke.Text = 'コピー完了・古い鍵を失効'
$btnRevoke.Location = New-Object System.Drawing.Point(24, $script:rowY)
$btnRevoke.Size = New-Object System.Drawing.Size(240, 28)
$btnRevoke.Enabled = $false
$btnRevoke.Add_Click({
    if (Test-ServerActionBusy) { Set-Status 'サーバー操作中です'; return }
    $btnRevoke.Enabled = $false
    try {
        $newId = $script:LastNewKeyId
        $oldId = $script:LastOldKeyId
        if (-not $newId -or -not $oldId) {
            Set-Status '失効対象の鍵IDが登録されていません'
            return
        }
        $cfg = Get-PcagentConfig
        if ($newId -eq $oldId -or -not (Test-PcagentRotationTarget -Config $cfg -RotationConfig $script:RotationConfig)) {
            Set-Status '登録時の設定または鍵 ID が一致しないため失効しません'
            return
        }
        $verified = $false
        $chk = Test-PcagentDriveKey -ExpectedKeyId $newId -Config $cfg
        if ($chk.Verified) {
            $verified = $true
        } elseif ($chk.Missing) {
            # Drive に到達できない場合は確認ダイアログ
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "Drive の鍵フォルダを確認できませんでした。`r`nvm-keys の中身3点を Drive にコピーしましたか？",
                'pcagent', 'YesNo', 'Question')
            if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { $verified = $true }
        } else {
            Set-Status "失効しませんでした: $($chk.Message)"
            return
        }
        if (-not $verified) {
            Set-Status '失効をキャンセルしました（古い鍵は残っています）'
            return
        }
        $r = Revoke-PcagentOldKey -OldKeyId $oldId -NewKeyId $newId -Config $cfg -RotationConfig $script:RotationConfig
        if (-not $r.Ok) {
            Set-Status "古い鍵の失効に失敗しました: $($r.Message)"
            return
        }
        # .old ファイルを消して完了
        $keyDir = $cfg['KEY_DIR']
        foreach ($name in @('client.key.old', 'token.old')) {
            $f = Join-Path $keyDir $name
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
        $script:LastNewKeyId = ''
        $script:LastOldKeyId = ''
        $script:RotationConfig = $null
        $script:RevokeArmed = $false
        Set-Status "完了しました。古い鍵（$oldId）を失効しました。$($r.Message)"
    } catch {
        Set-Status "失効処理に失敗しました: $($_.Exception.Message)"
    } finally {
        $btnRevoke.Enabled = $script:RevokeArmed
        Refresh-Status
    }
})
$form.Controls.Add($btnRevoke)
$script:rowY += 40

# ================================================================ 設定
Add-SectionLabel '設定'
$lblFolderCap = New-Object System.Windows.Forms.Label
$lblFolderCap.Text = 'Drive 鍵フォルダ:'
$lblFolderCap.AutoSize = $true
$lblFolderCap.Location = New-Object System.Drawing.Point(24, ($script:rowY + 3))
$form.Controls.Add($lblFolderCap)

$txtKeyFolder = New-Object System.Windows.Forms.TextBox
$txtKeyFolder.Text = $script:Config['KEY_FOLDER']
$txtKeyFolder.Location = New-Object System.Drawing.Point(150, $script:rowY)
$txtKeyFolder.Size = New-Object System.Drawing.Size(280, 24)
$form.Controls.Add($txtKeyFolder)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '参照'
$btnBrowse.Location = New-Object System.Drawing.Point(440, ($script:rowY - 1))
$btnBrowse.Size = New-Object System.Drawing.Size(64, 26)
$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '鍵をコピーするフォルダを選んでください（例: Google Drive の鍵フォルダ）'
    if ($txtKeyFolder.Text -and (Test-Path -LiteralPath $txtKeyFolder.Text)) {
        $dlg.SelectedPath = $txtKeyFolder.Text
    }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtKeyFolder.Text = $dlg.SelectedPath
    }
    $dlg.Dispose()
})
$form.Controls.Add($btnBrowse)
$script:rowY += 30

$btnSaveSettings = New-Object System.Windows.Forms.Button
$btnSaveSettings.Text = '保存・リンク'
$btnSaveSettings.Location = New-Object System.Drawing.Point(150, $script:rowY)
$btnSaveSettings.Size = New-Object System.Drawing.Size(100, 26)
$btnSaveSettings.Add_Click({
    if (Test-ServerActionBusy) { Set-Status 'サーバー操作中です'; return }
    if ($script:RevokeArmed) { Set-Status '前回の鍵更新を先に完了してください'; return }
    $folder = $txtKeyFolder.Text.Trim()
    if (-not $folder) { Set-Status '鍵フォルダを選択してください'; return }
    $answer = [System.Windows.Forms.MessageBox]::Show(
        '鍵をリンクし直すと、旧リンクの鍵を失効させてサーバーを再起動します。実行中のジョブも終了します。旧形式の未登録鍵の場合、同期完了・正しいペアであることを確認してください。続けますか？',
        'pcagent 鍵リンク', 'YesNo', 'Warning')
    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    $script:LinkFolder = $folder
    $script:LinkExpiry = $dtpExpiry.Value.ToString('yyyy-MM-dd')
    $script:LinkLegacy = $true
    $script:LinkExpected = ''
    Request-ServerAction 'link'
})
$form.Controls.Add($btnSaveSettings)
$lblLinkState = New-Object System.Windows.Forms.Label
$lblLinkState.Location = New-Object System.Drawing.Point(260, $script:rowY)
$lblLinkState.Size = New-Object System.Drawing.Size(256, 26)
$lblLinkState.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$lblLinkState.ForeColor = [System.Drawing.Color]::DarkOrange
$lblLinkState.Font = New-Object System.Drawing.Font($form.Font, [System.Drawing.FontStyle]::Bold)
$lblLinkState.Text = '！ 確認中'
$form.Controls.Add($lblLinkState)
$txtKeyFolder.Add_TextChanged({ Update-LinkIndicator })
$script:rowY += 34

$lblKeyDir = New-Object System.Windows.Forms.Label
$lblKeyDir.AutoSize = $true
$lblKeyDir.Location = New-Object System.Drawing.Point(24, $script:rowY)
$form.Controls.Add($lblKeyDir)
$script:rowY += 20
$lblInstallDir = New-Object System.Windows.Forms.Label
$lblInstallDir.AutoSize = $true
$lblInstallDir.Location = New-Object System.Drawing.Point(24, $script:rowY)
$form.Controls.Add($lblInstallDir)
$script:rowY += 20

# ================================================================ ステータス（最新1件、最大2行）
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.AutoSize = $false
$lblStatus.AutoEllipsis = $true
$lblStatus.ForeColor = [System.Drawing.Color]::DimGray
$lblStatus.TextAlign = [System.Drawing.ContentAlignment]::TopLeft
$lblStatus.Location = New-Object System.Drawing.Point(12, $script:rowY)
$lblStatus.Size = New-Object System.Drawing.Size(516, (2 * $lblStatus.Font.Height + 2))
$form.Controls.Add($lblStatus)
# Fixed top-left coordinates allow AutoScroll to expose all rows on shrink.
$form.ClientSize = New-Object System.Drawing.Size(540, ($lblStatus.Bottom + 10))
$form.AutoScrollMargin = New-Object System.Drawing.Size(0, 10)
$statusTip = New-Object System.Windows.Forms.ToolTip

# ================================================================ 状態表示関数
function Set-Status {
    param([string]$Text)
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $lblStatus.Text = "[$stamp] " + (($Text -replace '\s*[\r\n]+\s*', ' ').Trim())
    $statusTip.SetToolTip($lblStatus, $Text)
}

function Update-LinkIndicator {
    $dirty = -not (Test-PcagentSameFolder $txtKeyFolder.Text.Trim() $script:SavedKeyFolder)
    $link = $script:CurrentLinkStatus
    $mark = if ($dirty) { '！ 未保存・未リンク' }
        elseif ($null -eq $link) { '！ 確認中' }
        elseif ($link.State -eq 'matched') { '' }
        elseif ($link.State -eq 'pending') { '！ 鍵更新未完了' }
        else { '！ 未リンク' }
    $lblLinkState.Text = $mark
    $lblLinkState.Visible = [bool]$mark
}

function Update-CopyLinkHint {
    param($Link)
    $script:CurrentLinkStatus = $Link
    $lblCopyLink.Text = if ($null -eq $Link) { '鍵フォルダ確認中…' }
        elseif ($Link.State -eq 'matched') { '' }
        elseif ($Link.Missing) { '鍵未配置・設定の「参照」を確認' }
        elseif ($Link.State -eq 'pending') { '鍵更新・コピー完了待ち' }
        else { '鍵リンク未確認（コピー時に詳細表示）' }
    Update-LinkIndicator
}

# A child label is non-activating: no secondary window, no focus transfer.
$script:ToastLabel = $null
$script:ToastTimer = $null
function Close-Toast {
    $timer = $script:ToastTimer
    $label = $script:ToastLabel
    $script:ToastTimer = $null
    $script:ToastLabel = $null
    try {
        if ($timer) { try { $timer.Stop() } finally { $timer.Dispose() } }
    } finally {
        if ($label) {
            try { if ($label.Parent) { $label.Parent.Controls.Remove($label) } }
            finally { $label.Dispose() }
        }
    }
}

function Show-Toast {
    param([string]$Text)
    try {
        Close-Toast
        $label = New-Object System.Windows.Forms.Label
        $script:ToastLabel = $label
        $label.Text = $Text
        $label.BackColor = [System.Drawing.Color]::FromArgb(48, 48, 48)
        $label.ForeColor = [System.Drawing.Color]::White
        $label.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
        $label.Size = New-Object System.Drawing.Size(240, 36)
        $label.Location = New-Object System.Drawing.Point(
            ([Math]::Max(0, $form.ClientSize.Width - $label.Width - 12)),
            ([Math]::Max(0, $form.ClientSize.Height - $label.Height - 12)))
        $label.Anchor = [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Right
        $form.Controls.Add($label)
        $label.BringToFront()
        $timer = New-Object System.Windows.Forms.Timer
        $script:ToastTimer = $timer
        $timer.Interval = 1800
        $timer.Add_Tick({
            param($sender, $e)
            if ([object]::ReferenceEquals($sender, $script:ToastTimer)) { Close-Toast }
        })
        $timer.Start()
    } catch {
        # Clipboard copy already succeeded. A notification failure must not
        # turn it into a reported copy failure or leave a timer behind.
        try { Close-Toast } catch {}
    }
}

# 接続情報・鍵・パスのラベル更新
function Update-KeyLabels {
    $script:KeyInfo = Read-KeyInfo
    if ($script:KeyInfo['CREDENTIAL_ID']) {
        $lblKeyId.Text = $script:KeyInfo['CREDENTIAL_ID']
        $lblExpires.Text = $script:KeyInfo['EXPIRES']
    } else {
        $lblKeyId.Text = '未設定（初期設定を実行してください）'
        $lblExpires.Text = ''
    }
    $lblKeyInfo.Text = if ($script:KeyInfo['CREDENTIAL_ID']) { "$($script:KeyInfo['CREDENTIAL_ID'])（期限 $($script:KeyInfo['EXPIRES'])）" } else { '未設定（初期設定を実行してください）' }
    $lblKeyDir.Text = "VM へ渡す鍵: $($script:Config['VM_KEYS_DIR'])"
    $lblInstallDir.Text = "インストール先: $($script:Config['INSTALL_DIR'])"
}

function Test-ServerActionBusy {
    return ($script:PendingAction -ne '' -or ($null -ne $script:Worker -and $script:Worker.Action -ne 'status'))
}

# All I/O for start/stop/status runs in one background PowerShell instance.
# The UI timer only polls completion and applies results on the UI thread.
function Start-StatusWorker {
    param([string]$Action)
    if ($null -ne $script:Worker) { return }
    $ps = [PowerShell]::Create()
    try {
        [void]$ps.AddScript({
            param($common, $action, $folder, $expiry, $legacy, $expected, $skipLink)
            $ErrorActionPreference = 'Stop'
            . $common
            $result = $null
            try {
                switch ($action) {
                    'start' {
                        $info = Read-KeyInfo
                        if (-not $info['CREDENTIAL_ID']) { $result = [pscustomobject]@{ Ok=$false; Message='先に鍵をリンクまたは初期設定してください' } }
                        else {
                            $cfg = Get-PcagentConfig
                            $probe = Get-PcagentFolderLink -Config $cfg
                            if ($probe.Ok -and $probe.State -eq 'registered' -and $probe.KeyId -eq $info['CREDENTIAL_ID']) {
                                $result = Start-PcagentServer -KeepFunnelOff
                                if ($result.Ok -and (Test-PcagentKeyConnection -KeyDirectory $cfg['KEY_FOLDER'] -Config $cfg -ExpectedKeyId $probe.KeyId).Verified) { $result = Start-PcagentServer }
                                elseif ($result.Ok) { $result = [pscustomobject]@{ Ok=$false; Message='起動後の鍵認証に失敗しました。Funnel は公開しません' } }
                            } else { $result = Start-PcagentServer }
                        }
                    }
                    'link' { $result = Invoke-PcagentFolderRelink -Folder $folder -ExpiresDate $expiry -CommonPath $common -AllowLegacy:$legacy -ExpectedId $expected }
                    'stop'  { $result = Invoke-PcagentStopProcess -CommonPath $common }
                }
            } catch {
                $result = [pscustomobject]@{ Ok = $false; Message = "サーバー操作に失敗（$($_.Exception.GetType().Name)）" }
            }
            $snapshot = $null
            try { $snapshot = Get-PcagentSnapshot } catch { }
            if ($action -eq 'stop' -and $result.Ok -and
                ($null -eq $snapshot -or -not $snapshot.Runtime.Stopped -or $snapshot.Funnel -ne 'off')) {
                $result.Ok = $false
                $result.Message += ' / GUI 側の再確認と一致しません（要確認）'
            }
            $link = $null
            $savedFolder = ''
            if ($action -eq 'status') {
                try {
                    $savedFolder = (Get-PcagentConfig)['KEY_FOLDER']
                    if (-not $skipLink) { $link = Get-PcagentLinkStatus }
                    if (-not (Test-PcagentSameFolder $savedFolder (Get-PcagentConfig)['KEY_FOLDER'])) {
                        $savedFolder = ''
                        $link = $null
                    }
                } catch { $savedFolder = ''; $link = $null }
            }
            [pscustomobject]@{ Result = $result; Snapshot = $snapshot; Link = $link; SavedFolder = $savedFolder }
        }.ToString()).AddArgument($script:CommonPath).AddArgument($Action).AddArgument($script:LinkFolder).AddArgument($script:LinkExpiry).AddArgument($script:LinkLegacy).AddArgument($script:LinkExpected).AddArgument($script:RevokeArmed)
        $script:Worker = [pscustomobject]@{ Pipeline = $ps; Async = $ps.BeginInvoke(); Action = $Action }
    } catch {
        $ps.Dispose()
        Set-Status 'バックグラウンド処理を起動できませんでした'
        $lblServer.Text = '不明（状態取得失敗）'
        $lblFunnel.Text = '不明'
        $btnStop.Enabled = $true
        $btnStart.Enabled = $false
    }
}

function Request-ServerAction {
    param([string]$Action)
    if (Test-ServerActionBusy) { return }
    # Keep the clicked button enabled during I/O. The busy guard prevents
    # duplicate execution without moving focus into the key expiry picker.
    $script:PendingAction = $Action
    if ($Action -eq 'stop') {
        $lblServer.Text = '停止処理中…'
        $lblFunnel.Text = '確認中…'
        Set-Status 'サーバーを停止しています…'
    } elseif ($Action -eq 'link') {
        Update-CopyLinkHint $null
        $lblServer.Text = '鍵リンク処理中…'
        Set-Status '鍵をリンクしています（旧鍵の失効・必要に応じ再起動）…'
    } else {
        $lblServer.Text = '起動処理中…'
        Set-Status 'サーバーを起動しています…'
    }
    if ($null -eq $script:Worker) {
        $script:PendingAction = ''
        Start-StatusWorker $Action
    }
}

function Update-StatusView {
    param($Snapshot, [string]$Action = 'status')
    if ($null -eq $Snapshot) {
        $lblServer.Text = '不明（状態取得失敗）'
        $lblFunnel.Text = '不明'
        $txtConnections.Text = '状態取得失敗（最近の接続は不明）'
        $btnStop.Enabled = $true
        if ($btnStart.Focused) { [void]$btnStop.Focus() }
        $btnStart.Enabled = $false
        return
    }
    $rt = $Snapshot.Runtime
    if ($Snapshot.Url) { $lblUrl.Text = $Snapshot.Url }
    else { $lblUrl.Text = '（URL 未確認）' }
    if ($rt.Stopped) { $lblServer.Text = '停止中（ポート閉鎖確認済み）' }
    elseif ($rt.Running) { $lblServer.Text = '起動中' }
    else { $lblServer.Text = "異常・確認中（PID: $($rt.ProcessIds -join ',')、ポート: $($rt.Port)）" }
    switch ($Snapshot.Funnel) {
        'on'       { $lblFunnel.Text = 'オン（公開設定あり）' }
        'off'      { $lblFunnel.Text = 'オフ（公開解除設定確認済み）' }
        'occupied' { $lblFunnel.Text = '他用途で使用中' }
        default    { $lblFunnel.Text = '不明（要確認）' }
    }
    $startEnabled = ($rt.Stopped -or ($rt.Running -and $Snapshot.Funnel -eq 'off')) -and $Snapshot.Funnel -in @('on','off')
    $stopEnabled = -not ($rt.Stopped -and $Snapshot.Funnel -eq 'off')
    # Enable the destination before disabling the focused button. For a
    # completed stop, explicitly select Start (or Copy if Start unavailable).
    if ($startEnabled) { $btnStart.Enabled = $true }
    if ($stopEnabled) { $btnStop.Enabled = $true }
    if (($btnStop.Focused -or $Action -eq 'stop') -and -not $stopEnabled) {
        if ($startEnabled) { [void]$btnStart.Focus() } else { [void]$btnCopy.Focus() }
    } elseif (($btnStart.Focused -or $Action -eq 'start') -and -not $startEnabled) {
        if ($stopEnabled) { [void]$btnStop.Focus() } else { [void]$btnCopy.Focus() }
    }
    $btnStart.Enabled = $startEnabled
    $btnStop.Enabled = $stopEnabled
    $txtConnections.Lines = [string[]]@($Snapshot.Connections)
    $txtConnections.SelectionStart = 0
    $txtConnections.ScrollToCaret()
}

function Refresh-Status {
    Update-KeyLabels
    $script:NextRefresh = [DateTime]::UtcNow
    if ($script:RevokeArmed) { Update-CopyLinkHint ([pscustomobject]@{ State = 'pending'; Missing = $false }) }
    else { Update-CopyLinkHint $null }
    if ($null -eq $script:Worker -and -not (Test-ServerActionBusy)) { Start-StatusWorker 'status' }
}

function Complete-StatusWorker {
    $w = $script:Worker
    if ($null -eq $w -or -not $w.Async.IsCompleted) { return }
    $data = $null
    try {
        $items = @($w.Pipeline.EndInvoke($w.Async))
        if ($items.Count -eq 1) { $data = $items[0] }
    } catch { }
    finally {
        $w.Pipeline.Dispose()
        $script:Worker = $null
    }
    if ($script:PendingAction) {
        $next = $script:PendingAction
        $script:PendingAction = ''
        Start-StatusWorker $next
        return
    }
    if ($w.Action -ne 'status') {
        if ($data -and $data.Result) {
            if ($data.Result.Ok) { Set-Status $data.Result.Message }
            else { Set-Status ("未完了: " + $data.Result.Message) }
        } else { Set-Status '操作結果を確認できませんでした' }
    }
    $snapshot = $null
    if ($data) { $snapshot = $data.Snapshot }
    Update-StatusView -Snapshot $snapshot -Action $w.Action
    $script:NextRefresh = [DateTime]::UtcNow.AddSeconds(5)
    if ($w.Action -eq 'link') {
        $oldSaved = $script:SavedKeyFolder
        $script:Config = Get-PcagentConfig
        $script:SavedKeyFolder = $script:Config['KEY_FOLDER']
        # Preserve a new edit made while a background link was in flight.
        if ((Test-PcagentSameFolder $txtKeyFolder.Text.Trim() $oldSaved) -or
            (Test-PcagentSameFolder $txtKeyFolder.Text.Trim() $script:LinkFolder)) {
            $txtKeyFolder.Text = $script:SavedKeyFolder
        }
        Update-CopyLinkHint $null
        Update-KeyLabels
    }
    if ($w.Action -eq 'status') {
        $script:SavedKeyFolder = if ($data) { [string]$data.SavedFolder } else { '' }
        if ($script:RevokeArmed) { Update-CopyLinkHint ([pscustomobject]@{ State = 'pending'; Missing = $false }) }
        elseif ($data) { Update-CopyLinkHint $data.Link }
        else { Update-CopyLinkHint $null }
    }
    if ($w.Action -eq 'status' -and $data -and $data.Link -and -not $script:RevokeArmed) {
        $link = $data.Link
        if ($link.Message -ne $script:LastLinkNotice) {
            if ($link.Missing) { Set-Status '鍵未配置・同期未完了です。設定の「参照」・「保存・リンク」を確認してください' }
            else { Set-Status $link.Message }
            $script:LastLinkNotice = $link.Message
        }
        if ($link.State -eq 'changed') {
            $fingerprint = "$($link.Folder)|$($link.KeyId)|$($link.Expires)"
            if ($fingerprint -ne $script:LastLinkAttempt) {
                $script:LastLinkAttempt = $fingerprint
                $script:LinkFolder = $link.Folder
                $script:LinkExpiry = $dtpExpiry.Value.ToString('yyyy-MM-dd')
                $script:LinkLegacy = $false
                $script:LinkExpected = $link.KeyId
                Request-ServerAction 'link'
            }
        } elseif ($link.State -eq 'matched') { $script:LastLinkAttempt = '' }
    }
}

# ================================================================ 初回チェック
function Invoke-FirstRunIfNeeded {
    $pending = Get-PcagentPendingRotation
    if ($pending) {
        $script:LastOldKeyId = $pending.OldId
        $script:LastNewKeyId = $pending.NewId
        $script:RotationConfig = $pending.RotationConfig
        $script:RevokeArmed = $true
        $btnRevoke.Enabled = $true
        Set-Status '前回の鍵更新が未完了です。Drive コピー・旧鍵失効を完了してください'
        return
    }
    if (Get-PcagentIsFirstRun) {
        Set-Status '初回起動です。既存の Drive 鍵を使う場合は鍵フォルダを指定して保存・リンクしてください'
        $probe = Get-PcagentFolderLink -Config (Get-PcagentConfig)
        if ($probe.Ok -or -not $probe.Missing) { return }
        $cfg = Get-PcagentConfig
        $folder = Resolve-ScriptPath $cfg['KEY_FOLDER']
        if (Test-Path -LiteralPath $folder) { return }
        $answer = [System.Windows.Forms.MessageBox]::Show('既存の鍵フォルダが見つかりません。新しい鍵を生成しますか？ 別PCの鍵を使用する場合は「いいえ」を選択してください。','pcagent 初期設定','YesNo','Question')
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        $r = Initialize-Pcagent
        if ($r.Ok) {
            Set-Status '初期設定が完了しました。鍵の配置・リンクを確認してください'
            Update-CopyLinkHint (Get-PcagentLinkStatus)
            [void][System.Windows.Forms.MessageBox]::Show($form, $r.Message, 'pcagent 初期設定・鍵の配置', 'OK', 'Information')
        } else {
            Set-Status '初期設定に失敗しました（詳細を確認）'
            [void][System.Windows.Forms.MessageBox]::Show($form, $r.Message, 'pcagent 初期設定', 'OK', 'Warning')
        }
    }
}

# ================================================================ 起動
Invoke-FirstRunIfNeeded
Refresh-Status

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    Complete-StatusWorker
    if ($null -eq $script:Worker -and [DateTime]::UtcNow -ge $script:NextRefresh) {
        Start-StatusWorker 'status'
    }
})
$form.Add_FormClosing({
    param($sender, $e)
    if (Test-ServerActionBusy) {
        $e.Cancel = $true
        Set-Status '起動・停止処理の完了を確認してから閉じてください'
    }
})
$timer.Start()
try { [void]$form.ShowDialog() }
finally {
    try { Close-Toast } catch {}
    $timer.Stop()
    $timer.Dispose()
    $statusTip.Dispose()
    if ($null -ne $script:Worker) {
        try { $script:Worker.Pipeline.Stop() } catch { }
        $script:Worker.Pipeline.Dispose()
    }
    $form.Dispose()
}