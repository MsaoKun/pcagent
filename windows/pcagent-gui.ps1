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
$script:LastSnapshot = $null
$script:McpDialog = $null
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
$btnStop.Tag = 'stop'
$btnStop.Add_Click({ Request-ServerAction ([string]$btnStop.Tag) })
$form.Controls.Add($btnStop)

$lblMcp = New-Object System.Windows.Forms.Label
$lblMcp.Text = 'Gemini MCP: 確認中'
$lblMcp.Location = New-Object System.Drawing.Point(244, $script:rowY)
$lblMcp.Size = New-Object System.Drawing.Size(126, 28)
$lblMcp.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$form.Controls.Add($lblMcp)

$btnMcp = New-Object System.Windows.Forms.Button
$btnMcp.Text = 'Gemini MCP 管理'
$btnMcp.Location = New-Object System.Drawing.Point(374, $script:rowY)
$btnMcp.Size = New-Object System.Drawing.Size(130, 28)
$btnMcp.Add_Click({
    if (Test-ServerActionBusy) { Set-Status 'サーバー操作中です'; return }
    Show-McpDialog
})
$form.Controls.Add($btnMcp)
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
                    'start' { $result = Start-PcagentGuiServer }
                    'link' { $result = Invoke-PcagentFolderRelink -Folder $folder -ExpiresDate $expiry -CommonPath $common -AllowLegacy:$legacy -ExpectedId $expected }
                    'unpublish' { $result = Disable-PcagentStaleFunnel }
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
    } elseif ($Action -eq 'unpublish') {
        $lblFunnel.Text = '公開解除中…'
        Set-Status '残存する公開設定のみ解除しています…'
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
    $script:LastSnapshot = $Snapshot
    $form.Text = 'pcagent'
    if ($Snapshot -and $Snapshot.ServerId -cmatch '^[0-9a-f]{32}$') {
        $form.Text = 'pcagent — ID: ' + $Snapshot.ServerId.Substring(0,12)
    }
    Update-McpIndicator
    $btnStop.Text = '停止'
    $btnStop.Tag = 'stop'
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
    # Mixed states offer two real choices, not contradictory server states.
    if ($rt.Stopped -and $Snapshot.Funnel -eq 'on') { $btnStop.Text = '公開解除'; $btnStop.Tag = 'unpublish' }
    # Enable the destination before disabling the focused button. For a
    # completed stop, explicitly select Start (or Copy if Start unavailable).
    if ($startEnabled) { $btnStart.Enabled = $true }
    if ($stopEnabled) { $btnStop.Enabled = $true }
    if (($btnStop.Focused -or $Action -in @('stop','unpublish')) -and -not $stopEnabled) {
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


# ---------------------------------------------------------------- Google/Gemini MCP 管理（メイン画面の高さは変更しない）
function Update-McpIndicator {
    $view = if ($script:LastSnapshot) { $script:LastSnapshot.Mcp } else { $null }
    $lblMcp.ForeColor = [System.Drawing.Color]::DimGray
    $stateText = if (-not $view) { '不明' }
        elseif ($view.State -eq 'stopped') { if ($view.Configured) { '次回 ON' } else { 'OFF' } }
        elseif ($view.State -eq 'on' -and $view.Configured) { 'ON' }
        elseif ($view.State -eq 'off' -and -not $view.Configured) { 'OFF' }
        else { '要確認' }
    $lblMcp.Text = "Gemini MCP: $stateText"
    if ($stateText -eq 'ON') { $lblMcp.ForeColor = [System.Drawing.Color]::DarkGreen }
    if ($stateText -eq '要確認') { $lblMcp.ForeColor = [System.Drawing.Color]::DarkOrange }
}

function Get-McpSelectedRow {
    $d = $script:McpDialog
    if ($d -and $d.List.SelectedItems.Count -eq 1) { return $d.List.SelectedItems[0].Tag }
    return $null
}

function Update-McpDialogButtons {
    $d = $script:McpDialog
    if (-not $d) { return }
    $view = if ($script:LastSnapshot) { $script:LastSnapshot.Mcp } else { $null }
    $idle = -not $d.Busy -and -not (Test-ServerActionBusy)
    $stopped = $view -and $view.State -eq 'stopped'
    $ready = $view -and $view.State -eq 'on' -and $view.Origin -ceq $d.Origin
    $d.EnabledBox.Enabled = $idle -and $stopped
    $d.Apply.Enabled = $d.EnabledBox.Enabled -and ($d.EnabledBox.Checked -ne $d.Configured)
    $d.Open.Enabled = $idle -and $ready -and $d.ListValid
    $d.CloseEnrollment.Enabled = $idle -and $d.ListValid
    $row = Get-McpSelectedRow
    $pending = $row -and $row.request_id -and -not $row.decision
    $grant = $row -and $row.grant_id -and $row.revoked -ceq 'false'
    $d.Approve.Enabled = $idle -and $ready -and $d.ListValid -and $pending
    $d.Deny.Enabled = $idle -and $ready -and $d.ListValid -and $pending
    $d.Revoke.Enabled = $idle -and $d.ListValid -and $grant
    $d.Refresh.Enabled = $idle
    $d.Detail.Text = if ($row) {
        @("Client ID: $($row.client_id)", "Request / Grant ID: $($row.request_id)$($row.grant_id)",
          "アプリ名（自己申告）: $($row.client_name_unverified)", "scope: $($row.scope)",
          "権限: $($row.capability)", "Callback: $($row.redirect_uri)", "期限（UTC）: $($row.expires)") -join [Environment]::NewLine
    } else { '一覧から連携リクエストまたは Grant を選択してください。' }
}

function Refresh-McpDialog {
    $d = $script:McpDialog
    if (-not $d -or $d.Busy) { return }
    if (Test-ServerActionBusy) { $d.ListValid = $false; Update-McpDialogButtons; return }
    $d.Busy = $true
    try {
        $cfg = Get-PcagentConfig
        $view = if ($script:LastSnapshot) { $script:LastSnapshot.Mcp } else { $null }
        # Use one exact store/origin for this dialog. Never operate on a new
        # data directory or hostname using a selection from the old one.
        if (-not (Test-PcagentSameFolder $cfg['DATA_DIR'] $d.DataDir)) { throw 'データフォルダが変わりました。管理画面を開き直してください' }
        $configured = $cfg['MCP_ENABLED'] -eq 'true'
        if ($configured -ne $d.Configured) { $d.Configured = $configured; $d.EnabledBox.Checked = $configured }
        $d.Runtime.Text = if ($view) { "Gemini 用: $($view.State)   /   設定: $(if ($configured) { 'ON' } else { 'OFF' })" } else { 'Gemini 用: 稼働状態不明' }
        if ($view -and $view.Origin -and $view.Origin -cne $d.Origin) { throw '公開 URL が変わりました。管理画面を開き直してください' }
        $rows = @()
        $exists = Test-Path -LiteralPath (Join-Path $d.DataDir 'oauth.json') -PathType Leaf
        # A healthy running MCP endpoint may have an empty/unobservable local
        # store. Trust a successful local admin list, not file existence alone.
        # Never treat a failed list as an empty successful result.
        $ready = $view -and $view.State -eq 'on' -and $d.Origin -and $view.Origin -ceq $d.Origin
        $canList = $exists -or $ready
        if ($canList) {
            if (-not $d.Origin) { throw '公開 URL を確認できません。Tailscale を確認してください' }
            $rows = @(Invoke-PcagentMcpAdmin -Action list -Config $cfg -Origin $d.Origin)
        }
        $selected = Get-McpSelectedRow
        $selectedId = if ($selected) { [string]$selected.request_id + [string]$selected.grant_id } else { '' }
        $d.List.BeginUpdate()
        try {
            $d.List.Items.Clear()
            foreach ($row in $rows) {
                if ($null -eq $row) { continue }
                $pending = [bool]$row.request_id
                $id = if ($pending) { [string]$row.request_id } else { [string]$row.grant_id }
                if ($pending) {
                    if ($id -cnotmatch '^req_[A-Za-z0-9_-]{43}$') { throw '不正なリクエスト ID' }
                    $state = if ($row.decision -eq 'approve') { '承認済・交換待ち' } elseif ($row.decision -eq 'deny') { '拒否済' } else { '承認待ち' }
                } else {
                    if ($id -cnotmatch '^grant_[A-Za-z0-9_-]{43}$') { throw '不正な Grant ID' }
                    $state = if ($row.revoked -ceq 'true') { '失効済' } else { '連携済' }
                }
                $name = if ($row.client_name_unverified) { [string]$row.client_name_unverified } else { '(名称なし)' }
                $item = New-Object System.Windows.Forms.ListViewItem($state)
                [void]$item.SubItems.Add($name)
                [void]$item.SubItems.Add($id.Substring(0, [Math]::Min(17,$id.Length)) + '…')
                [void]$item.SubItems.Add([string]$row.expires)
                $item.Tag = $row
                [void]$d.List.Items.Add($item)
                if ($id -ceq $selectedId) { $item.Selected = $true }
            }
        } finally { $d.List.EndUpdate() }
        $d.ListValid = $canList
        if (-not $canList) { $d.Status.Text = 'Gemini 用の連携ストアは未作成です。Gemini MCP を有効にしてサーバーを起動してください。' }
        elseif ($d.Status.Text -like '確認失敗:*' -or $d.Status.Text -like '*連携ストアは未作成*') { $d.Status.Text = 'Gemini 用の連携一覧を更新しました。' }
    } catch {
        $d.ListValid = $false
        $d.List.Items.Clear()
        $d.Status.Text = "確認失敗: $($_.Exception.Message)"
    } finally {
        $d.Busy = $false
        Update-McpDialogButtons
    }
}

function Invoke-McpDialogAction {
    param([string]$Action)
    $d = $script:McpDialog
    if (-not $d -or $d.Busy -or (Test-ServerActionBusy)) { return }
    # Re-read the list and preserve identity across confirmation. A modal
    # confirmation can pump timers: suppress refresh while it is active.
    $row = Get-McpSelectedRow
    $d.Busy = $true
    Update-McpDialogButtons
    try {
        $cfg = Get-PcagentConfig
        if (-not (Test-PcagentSameFolder $cfg['DATA_DIR'] $d.DataDir)) { throw 'データフォルダが変わりました。開き直してください' }
        if ($Action -eq 'apply') {
            $enable = $d.EnabledBox.Checked
            if ($enable) {
                $answer = [System.Windows.Forms.MessageBox]::Show($d.Form, 'Gemini MCP を有効にすると、新規に承認した連携は要求された権限に応じて PC のファイル操作・コマンド実行ができます。既存 pcctl と同じ信頼モデルで、サンドボックスではありません。設定を保存しますか？', 'Gemini MCP 有効化', 'YesNo', 'Warning')
                if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            }
            if (Test-ServerActionBusy) { throw 'サーバー操作中です' }
            $script:Config = Set-PcagentMcpEnabled -Enabled $enable
            $d.Configured = $enable
            $d.Status.Text = '設定を保存しました。次回サーバー起動時から適用します。'
            Refresh-Status
            return
        }
        if (-not $d.ListValid) { throw '一覧を確認できません。更新してください' }
        $id = ''
        if ($Action -in @('approve','deny')) {
            if (-not $row -or -not $row.request_id -or $row.decision) { throw '未決定のリクエストを選択してください' }
            $id = [string]$row.request_id
            if ($Action -eq 'approve') {
                $message = "ブラウザの Request ID と一致することを確認してください。" + [Environment]::NewLine + [Environment]::NewLine +
                    "Request ID: $id" + [Environment]::NewLine + "Client ID: $($row.client_id)" + [Environment]::NewLine +
                    "Callback: $($row.redirect_uri)" + [Environment]::NewLine + "scope: $($row.scope)" + [Environment]::NewLine + "権限: $($row.capability)"
                if ([System.Windows.Forms.MessageBox]::Show($d.Form,$message,'Gemini MCP 承認','YesNo','Warning') -ne [System.Windows.Forms.DialogResult]::Yes) { return }
            }
        } elseif ($Action -eq 'revoke') {
            if (-not $row -or -not $row.grant_id -or $row.revoked -cne 'false') { throw '有効な Grant を選択してください' }
            $id = [string]$row.grant_id
            if ([System.Windows.Forms.MessageBox]::Show($d.Form,("Grant を失効させますか？ 後続の呼び出しは拒否されます。受理済みのジョブは自動停止しません。" + [Environment]::NewLine + $id),'Gemini MCP 失効','YesNo','Warning') -ne [System.Windows.Forms.DialogResult]::Yes) { return }
        }
        if (Test-ServerActionBusy) { throw 'サーバー操作中です' }
        $actual = Get-PcagentMcpOrigin
        $cfg = Get-PcagentConfig
        if (-not (Test-PcagentSameFolder $cfg['DATA_DIR'] $d.DataDir) -or -not $actual -or $actual -cne $d.Origin) { throw '管理対象が変わりました。開き直してください' }
        if ($Action -in @('open','approve','deny')) {
            $view = Get-PcagentMcpView -Config $cfg -Runtime (Get-PcagentRuntimeState) -Origin $actual
            if ($view.State -ne 'on') { throw 'MCP の起動状態を確認できません' }
        }
        [void](Invoke-PcagentMcpAdmin -Action $Action -Id $id -Config $cfg -Origin $actual)
        $d.Status.Text = switch ($Action) {
            'open' { 'Gemini 用の新規連携を5分間受け付けます。上の URL は Gemini 用です。Devin の受付は変わりません。' }
            'close' { 'Gemini 用の新規連携の受付を停止しました。' }
            'approve' { 'Gemini 用のリクエストを承認しました。元のブラウザで連携を完了してください。' }
            'deny' { 'Gemini 用のリクエストを拒否しました。' }
            'revoke' { 'Gemini 用の Grant を失効しました。' }
        }
    } catch { $d.Status.Text = "確認失敗: $($_.Exception.Message)" }
    finally {
        $d.Busy = $false
        Refresh-McpDialog
    }
}

function Show-McpDialog {
    if ($script:McpDialog) { return }
    $cfg = Get-PcagentConfig
    $view = if ($script:LastSnapshot) { $script:LastSnapshot.Mcp } else { $null }
    $origin = if ($view) { [string]$view.Origin } else { '' }
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'pcagent — Google/Gemini MCP 管理'
    $dlg.ClientSize = New-Object System.Drawing.Size(670, 479)
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MinimizeBox = $false
    $dlg.MaximizeBox = $false
    $dlg.ShowInTaskbar = $false
    $timerMcp = New-Object System.Windows.Forms.Timer
    $timerMcp.Interval = 2000
    try {
        $d = [pscustomobject]@{ Form=$dlg; Origin=$origin; DataDir=$cfg['DATA_DIR']; Configured=($cfg['MCP_ENABLED'] -eq 'true'); Busy=$false; ListValid=$false;
            EnabledBox=$null; Apply=$null; Runtime=$null; List=$null; Detail=$null; Status=$null;
            Open=$null; CloseEnrollment=$null; Approve=$null; Deny=$null; Revoke=$null; Refresh=$null }
        $script:McpDialog = $d
        $d.EnabledBox = New-Object System.Windows.Forms.CheckBox
        $d.EnabledBox.Text = 'Gemini MCP を有効にする（停止中に変更）'
        $d.EnabledBox.Location = New-Object System.Drawing.Point(12,12)
        $d.EnabledBox.Size = New-Object System.Drawing.Size(310,26)
        $d.EnabledBox.Checked = $d.Configured
        $dlg.Controls.Add($d.EnabledBox)
        $d.EnabledBox.Add_CheckedChanged({ Update-McpDialogButtons })
        $d.Runtime = New-Object System.Windows.Forms.Label
        $d.Runtime.Location = New-Object System.Drawing.Point(12,43)
        $d.Runtime.Size = New-Object System.Drawing.Size(644,20)
        $dlg.Controls.Add($d.Runtime)
        $urlLabel = New-Object System.Windows.Forms.TextBox
        $urlLabel.Location = New-Object System.Drawing.Point(12,66)
        $urlLabel.Size = New-Object System.Drawing.Size(644,23)
        $urlLabel.ReadOnly = $true
        $urlLabel.Text = if ($origin) { "$origin/mcp" } else { 'Gemini 用の公開 URL 未確認' }
        $urlLabel.AccessibleName = 'Gemini 用の公開 URL（HTTPS 443）'
        $dlg.Controls.Add($urlLabel)
        $scopeNote = New-Object System.Windows.Forms.Label
        $scopeNote.Text = '対象は Google/Gemini（HTTPS 443）です。Devin は別の接続先で、この画面では受付・承認できません。'
        $scopeNote.Location = New-Object System.Drawing.Point(12,94)
        $scopeNote.Size = New-Object System.Drawing.Size(644,21)
        $dlg.Controls.Add($scopeNote)
        $d.List = New-Object System.Windows.Forms.ListView
        $d.List.Location = New-Object System.Drawing.Point(12,149)
        $d.List.Size = New-Object System.Drawing.Size(644,142)
        $d.List.View = 'Details'
        $d.List.FullRowSelect = $true
        $d.List.MultiSelect = $false
        $d.List.HideSelection = $false
        foreach ($col in @(@('状態',112),@('アプリ（自己申告）',175),@('ID',150),@('期限 UTC',190))) { [void]$d.List.Columns.Add([string]$col[0],[int]$col[1]) }
        $dlg.Controls.Add($d.List)
        $d.List.Add_SelectedIndexChanged({ if ($script:McpDialog -and -not $script:McpDialog.Busy) { Update-McpDialogButtons } })
        $d.Detail = New-Object System.Windows.Forms.TextBox
        $d.Detail.Location = New-Object System.Drawing.Point(12,297)
        $d.Detail.Size = New-Object System.Drawing.Size(644,105)
        $d.Detail.Multiline = $true
        $d.Detail.ReadOnly = $true
        $d.Detail.ScrollBars = 'Vertical'
        $dlg.Controls.Add($d.Detail)
        $d.Status = New-Object System.Windows.Forms.Label
        $d.Status.Location = New-Object System.Drawing.Point(12,441)
        $d.Status.Size = New-Object System.Drawing.Size(644,33)
        $d.Status.Text = 'Gemini の受付は開始後5分間有効。画面を閉じても期限まで継続します。'
        $dlg.Controls.Add($d.Status)
        foreach ($spec in @(
            @('Apply','設定保存',330,12,105),
            @('Open','Gemini 新規連携を受付',12,118,186),
            @('CloseEnrollment','受付停止',204,118,110),
            @('Refresh','一覧更新',320,118,110),
            @('Approve','承認',12,407,105),
            @('Deny','拒否',123,407,105),
            @('Revoke','Grant 失効',234,407,120)
        )) {
            $b = New-Object System.Windows.Forms.Button
            $b.Text = $spec[1]
            $b.Location = New-Object System.Drawing.Point([int]$spec[2],[int]$spec[3])
            $b.Size = New-Object System.Drawing.Size([int]$spec[4],28)
            $b.Enabled = $false
            $d.($spec[0]) = $b
            $dlg.Controls.Add($b)
        }
        $d.Apply.Add_Click({ Invoke-McpDialogAction 'apply' })
        $d.Open.Add_Click({ Invoke-McpDialogAction 'open' })
        $d.CloseEnrollment.Add_Click({ Invoke-McpDialogAction 'close' })
        $d.Refresh.Add_Click({ Refresh-McpDialog })
        $d.Approve.Add_Click({ Invoke-McpDialogAction 'approve' })
        $d.Deny.Add_Click({ Invoke-McpDialogAction 'deny' })
        $d.Revoke.Add_Click({ Invoke-McpDialogAction 'revoke' })
        $close = New-Object System.Windows.Forms.Button
        $close.Text = '閉じる'
        $close.Location = New-Object System.Drawing.Point(551,407)
        $close.Size = New-Object System.Drawing.Size(105,28)
        $close.Add_Click({ if ($script:McpDialog -and -not $script:McpDialog.Busy) { $script:McpDialog.Form.Close() } })
        $dlg.Controls.Add($close)
        $dlg.Add_FormClosing({ param($sender,$e); if ($script:McpDialog -and $script:McpDialog.Busy) { $e.Cancel = $true } })
        $timerMcp.Add_Tick({ Refresh-McpDialog })
        Refresh-McpDialog
        $timerMcp.Start()
        [void]$dlg.ShowDialog($form)
    } finally {
        $timerMcp.Stop()
        $timerMcp.Dispose()
        $script:McpDialog = $null
        $dlg.Dispose()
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