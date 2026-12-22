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

# Direct, keyboard-focusable entry points. Keep the row ahead of the
# connection details so it is visible even when the main screen is small.
$mcpEntry = New-Object System.Windows.Forms.FlowLayoutPanel
$mcpEntry.Location = New-Object System.Drawing.Point(12,$script:rowY)
$mcpEntry.AutoSize = $true
$mcpEntry.AutoSizeMode = 'GrowAndShrink'
$mcpEntry.WrapContents = $false
$mcpEntry.TabIndex = 0
$btnDevinMcp = New-Object System.Windows.Forms.Button
$btnDevinMcp.Text = 'Devin をつなぐ'
$btnDevinMcp.AccessibleName = 'Devin の登録・再接続'
$btnDevinMcp.AutoSize = $true
$btnDevinMcp.MinimumSize = New-Object System.Drawing.Size(80,27)
$btnDevinMcp.TabIndex = 0
$btnDevinMcp.Add_Click({
    if (Test-ServerActionBusy) { Set-Status 'サーバー操作中です'; return }
    Show-DevinMcpTargetPicker
})
$mcpEntry.Controls.Add($btnDevinMcp)
$btnGeminiMcp = New-Object System.Windows.Forms.Button
$btnGeminiMcp.Text = 'Gemini MCP 管理'
$btnGeminiMcp.AccessibleName = 'Google/Gemini の MCP 管理'
$btnGeminiMcp.AutoSize = $true
$btnGeminiMcp.MinimumSize = New-Object System.Drawing.Size(80,27)
$btnGeminiMcp.TabIndex = 1
$btnGeminiMcp.Add_Click({
    if (Test-ServerActionBusy) { Set-Status 'サーバー操作中です'; return }
    Show-McpDialog
})
$mcpEntry.Controls.Add($btnGeminiMcp)
$form.Controls.Add($mcpEntry)
$script:rowY += 40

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
Add-SectionLabel '最近の接続履歴（各最大5件）'
$lblConnHint = New-Object System.Windows.Forms.Label
$lblConnHint.Text = '直近5分の記録（現在の接続状態ではありません）'
$lblConnHint.AutoSize = $true
$lblConnHint.MaximumSize = New-Object System.Drawing.Size(290, 0)
$lblConnHint.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9)
$lblConnHint.ForeColor = [System.Drawing.Color]::DimGray
$lblConnHint.Location = New-Object System.Drawing.Point(24, $script:rowY)
$form.Controls.Add($lblConnHint)
$script:rowY += 33

$txtConnections = New-Object System.Windows.Forms.TextBox
$txtConnections.Multiline = $true
$txtConnections.ReadOnly = $true
$txtConnections.ScrollBars = 'Vertical'
$txtConnections.WordWrap = $true
$txtConnections.BackColor = [System.Drawing.Color]::White
$txtConnections.Font = New-Object System.Drawing.Font('Yu Gothic UI', 9)
$txtConnections.AccessibleName = '最近の接続履歴：Devin と Gemini / 標準接続'
$txtConnections.Location = New-Object System.Drawing.Point(24, $script:rowY)
$txtConnections.Size = New-Object System.Drawing.Size(492, 108)
$form.Controls.Add($txtConnections)
function Resize-ConnectionHistory {
    # Other legacy sections retain their fixed layout. The history needs no
    # horizontal scrolling at the same narrow width as the shortcuts above.
    $width = [Math]::Max(170, [Math]::Min(492, $form.ClientSize.Width - 48))
    $txtConnections.Width = $width
    $lblConnHint.MaximumSize = New-Object System.Drawing.Size($width,0)
}
$form.Add_ClientSizeChanged({ Resize-ConnectionHistory })
$script:rowY += 116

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
$mainWorking = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea
$mainHeight = [Math]::Min(($lblStatus.Bottom + 10),[Math]::Min(715,[Math]::Max(240,$mainWorking.Height - 65)))
$mainWidth = [Math]::Min(540,[Math]::Max(300,$mainWorking.Width - 40))
$form.ClientSize = New-Object System.Drawing.Size($mainWidth,$mainHeight)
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

function Update-ConnectionHistoryView {
    param($Snapshot)
    $devin = @($Snapshot.DevinConnections | Where-Object { $_ })
    $google = @($Snapshot.Connections | Where-Object { $_ })
    if (-not $devin) { $devin = @('状態取得失敗（履歴不明）') }
    if (-not $google) { $google = @('状態取得失敗（履歴不明）') }
    $lines = @('Devin') + $devin + @('', 'Gemini / 標準接続') + $google
    $text = $lines -join [Environment]::NewLine
    # Do not reset scrolling or text selection on an unchanged status poll.
    if ($txtConnections.Text -cne $text) { $txtConnections.Text = $text }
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
        Update-ConnectionHistoryView $null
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
    Update-ConnectionHistoryView $Snapshot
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

function Get-DevinNextAction {
    param($Dialog)
    if (-not $Dialog.ListValid -or -not $Dialog.DevinStatus) {
        return '接続先を確認できません。この画面を閉じ、メインの「Devin をつなぐ」から選び直してください。'
    }
    if (-not $Dialog.DevinStatus.client_id) { return '次は 1。「Client ID を作成」を押してください。' }
    $rows = @($Dialog.List.Items | ForEach-Object {$_.Tag})
    if (@($rows | Where-Object {$_.request_id -and -not $_.decision}).Count) {
        return '次は 4。ブラウザと同じ Request ID の行を選び、接続先と権限を確認して承認してください。'
    }
    if (@($rows | Where-Object {$_.request_id -and $_.decision -eq 'approve'}).Count) {
        return 'このPCでは承認済みです。元のブラウザへ戻り、Devinで接続が完了したか確認してください。'
    }
    if ($Dialog.DevinStatus.enrollment -eq 'full') {
        return '受付枠が上限です。4 の一覧で保留中のリクエストを確認してください。'
    }
    if (@($rows | Where-Object {$_.grant_id -and $_.revoked -ceq 'false'}).Count) {
        if ($Dialog.DevinStatus.enrollment -eq 'accepting') {
            return 'このPCに承認済みの連携があります。Devin側の接続状態を確認してください。再接続を始めた場合だけ、Devinの「Connect」へ進みます。'
        }
        return 'このPCに承認済みの連携があります。Devin側の接続状態を確認してください。再接続する場合は 2 から。'
    }
    if ($Dialog.DevinStatus.enrollment -eq 'accepting') {
        return '次は 3。受付中です。Devinの設定画面へ戻り「Connect」を押してください。'
    }
    return '次は 2。Devin側に設定を保存し、その後 3 の「受付を開始」を押してください。'
}

function Update-McpDialogButtons {
    $d = $script:McpDialog
    if (-not $d) { return }
    $view = if ($script:LastSnapshot) { $script:LastSnapshot.Mcp } else { $null }
    $idle = -not $d.Busy -and -not (Test-ServerActionBusy)
    $stopped = $view -and $view.State -eq 'stopped'
    $ready = $view -and $view.State -eq 'on' -and $view.Origin -ceq $d.Origin
    if ($d.DevinTarget) {
        $ready = $null -ne $d.DevinStatus -and $d.ListValid
        $d.Provision.Enabled = $idle -and $ready -and -not $d.DevinStatus.client_id
        $d.CopyUrl.Enabled = $idle -and $ready
        $d.CopyClient.Enabled = $idle -and $ready -and [bool]$d.DevinStatus.client_id
        $d.Open.Enabled = $d.CopyClient.Enabled
        $d.NextAction.Text = Get-DevinNextAction -Dialog $d
    } else {
        $d.EnabledBox.Enabled = $idle -and $stopped
        $d.Apply.Enabled = $d.EnabledBox.Enabled -and ($d.EnabledBox.Checked -ne $d.Configured)
        $d.Open.Enabled = $idle -and $ready -and $d.ListValid
    }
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
        $rows = @()
        if ($d.DevinTarget) {
            $d.DevinStatus = $null
            $status = Confirm-PcagentDevinTarget -Target $d.DevinTarget
            $rows = @(Invoke-PcagentDevinStoreAdmin -Action list -Target $d.DevinTarget)
            $d.DevinStatus = $status
            $d.ClientId.Text = $status.client_id
            $d.Runtime.Text = switch ($status.enrollment) {
                'accepting' { 'Devin 専用: 新規認可を受付中' }
                'full' { 'Devin 専用: 未処理のリクエストが上限に達し、新規認可を受付できません' }
                'closed' { 'Devin 専用: 新規認可の受付停止中（既存連携は別）' }
            }
            $canList = $true
        } else {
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
        elseif ($d.Status.Text -like '確認失敗:*' -or $d.Status.Text -like '*連携ストアは未作成*') {
            $d.Status.Text = if ($d.DevinTarget) { 'Devin 専用の連携一覧を更新しました。' } else { 'Gemini 用の連携一覧を更新しました。' }
        }
    } catch {
        $d.ListValid = $false
        if ($d.DevinTarget) { $d.DevinStatus = $null; $d.ClientId.Clear(); $d.Runtime.Text = 'Devin 専用: 選択した稼働先を確認できません' }
        $d.List.Items.Clear()
        $d.Status.Text = "確認失敗: $($_.Exception.Message)"
    } finally {
        $d.Busy = $false
        Update-McpDialogButtons
    }
}

function Confirm-McpDialogMessage {
    param($Owner,[string]$Message,[string]$Title)
    return ([System.Windows.Forms.MessageBox]::Show($Owner,$Message,$Title,'YesNo','Warning','Button2') -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Set-McpGuiClipboard {
    param([string]$Value)
    [System.Windows.Forms.Clipboard]::SetText($Value)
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
        $label = if ($d.DevinTarget) { 'Devin 専用' } else { 'Gemini' }
        if ($d.DevinTarget) {
            if (-not $d.ListValid -or $Action -eq 'apply') { throw 'Devin の管理対象を確認できません。' }
            $initial = Confirm-PcagentDevinTarget -Target $d.DevinTarget
            if ($Action -in @('copy-url','copy-client')) {
                $fields = Get-PcagentDevinSetupFields -Target $d.DevinTarget -ClientId $initial.client_id
                if ($Action -eq 'copy-url') {
                    Set-McpGuiClipboard $fields.ServerUrl
                    $d.Status.Text = 'Server URL をコピーしました。Devin の HTTP 設定の URL 欄に貼り付けてください。'
                } else {
                    if (-not $fields.ClientId) { throw '先に Devin 用のクライアント ID を作成してください。' }
                    Set-McpGuiClipboard $fields.ClientId
                    $d.Status.Text = '公開クライアント ID をコピーしました。Devin の OAuth credentials に貼り付けてください。'
                }
                return
            }
            if ($Action -eq 'provision-devin-files') {
                if ($initial.client_id) { throw 'Devin 用のクライアント ID は設定済みです。' }
                if (-not (Confirm-McpDialogMessage -Owner $d.Form -Message 'Devin 用のクライアント ID を作成します。これだけではファイル操作は許可されません。' -Title 'Devin クライアント ID 作成')) { return }
            } elseif ($Action -eq 'open' -and -not $initial.client_id) { throw '先に Devin 用のクライアント ID を作成してください。' }
        } else {
            $cfg = Get-PcagentConfig
            if (-not (Test-PcagentSameFolder $cfg['DATA_DIR'] $d.DataDir)) { throw 'データフォルダが変わりました。開き直してください' }
        }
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
                if ($d.DevinTarget -and ($row.client_id -cne $initial.client_id -or
                    $row.redirect_uri -cne 'https://api.devin.ai/mcp/oauth/callback' -or
                    $row.scope -cnotin @('mcp:read','mcp:write','mcp:read mcp:write'))) { throw '選択した Devin のクライアント・Callback・権限を照合できません。' }
                $message = "元のブラウザの Request ID と一致する場合だけ承認してください。" + [Environment]::NewLine +
                    "接続先: $($d.Origin)" + [Environment]::NewLine +
                    "Request ID: $id" + [Environment]::NewLine + "Client ID: $($row.client_id)" + [Environment]::NewLine +
                    "Callback: $($row.redirect_uri)" + [Environment]::NewLine + "scope: $($row.scope)" + [Environment]::NewLine + "権限: $($row.capability)"
                if (-not (Confirm-McpDialogMessage -Owner $d.Form -Message $message -Title "$label MCP 承認")) { return }
            }
        } elseif ($Action -eq 'revoke') {
            if (-not $row -or -not $row.grant_id -or $row.revoked -cne 'false') { throw '有効な Grant を選択してください' }
            $id = [string]$row.grant_id
            if (-not (Confirm-McpDialogMessage -Owner $d.Form -Message ("Grant を失効させますか？ 後続の呼び出しは拒否されます。受理済みの処理は自動停止しません。" + [Environment]::NewLine + $id) -Title "$label MCP 失効")) { return }
        }
        if (Test-ServerActionBusy) { throw 'サーバー操作中です' }
        if ($d.DevinTarget) {
            $verified = Confirm-PcagentDevinTarget -Target $d.DevinTarget
            if ($verified.client_id -cne $initial.client_id) { throw 'Devin 用のクライアント ID が変わりました。' }
            [void](Invoke-PcagentDevinStoreAdmin -Action $Action -Id $id -Target $d.DevinTarget)
        } else {
            $actual = Get-PcagentMcpOrigin
            $cfg = Get-PcagentConfig
            if (-not (Test-PcagentSameFolder $cfg['DATA_DIR'] $d.DataDir) -or -not $actual -or $actual -cne $d.Origin) { throw '管理対象が変わりました。開き直してください' }
            if ($Action -in @('open','approve','deny')) {
                $view = Get-PcagentMcpView -Config $cfg -Runtime (Get-PcagentRuntimeState) -Origin $actual
                if ($view.State -ne 'on') { throw 'MCP の起動状態を確認できません' }
            }
            [void](Invoke-PcagentMcpAdmin -Action $Action -Id $id -Config $cfg -Origin $actual)
        }
        $d.Status.Text = switch ($Action) {
            'provision-devin-files' { 'Devin 用のクライアント ID を作成しました。URL と ID をそれぞれコピーできます。' }
            'open' {
                if ($d.DevinTarget) { 'Devin 専用の受付開始を要求しました。上の状態が「受付中」になってから Devin の Connect を押してください。' }
                else { 'Gemini 用の新規連携を5分間受け付けます。上の URL は Gemini 用です。Devin の受付は変わりません。' }
            }
            'close' { "$label の新規連携の受付を停止しました。" }
            'approve' { "$label のリクエストを承認しました。元のブラウザで連携を完了してください。" }
            'deny' { "$label のリクエストを拒否しました。" }
            'revoke' { "$label の Grant を失効しました。" }
        }
    } catch { $d.Status.Text = "確認失敗: $($_.Exception.Message)" }
    finally {
        $d.Busy = $false
        Refresh-McpDialog
    }
}


# Layout follows the available width. The single vertical scroller contains
# every control, including action rows; tabbing brings focused items into view.
function New-McpScrollableForm {
    param([string]$Title,[int]$Height = 510)
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = $Title
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'Sizable'
    $dialog.AutoScaleMode = 'Font'
    $dialog.MinimizeBox = $false
    $dialog.ShowInTaskbar = $false
    $dialog.MinimumSize = New-Object System.Drawing.Size(320,230)
    $working = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea
    $dialog.ClientSize = New-Object System.Drawing.Size(([Math]::Min(680,$working.Width - 50)),([Math]::Min($Height,$working.Height - 70)))

    $scroll = New-Object System.Windows.Forms.Panel
    $scroll.AutoScroll = $true
    $scroll.Dock = 'Fill'
    $scroll.TabIndex = 0
    $body = New-Object System.Windows.Forms.TableLayoutPanel
    $body.Dock = 'Top'
    $body.AutoSize = $true
    $body.AutoSizeMode = 'GrowAndShrink'
    $body.Padding = New-Object System.Windows.Forms.Padding(8)
    $body.ColumnCount = 1
    [void]$body.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent',100)))
    $scroll.Controls.Add($body)
    $dialog.Controls.Add($scroll)
    $scroll.Tag = $body
    $scroll.Add_Resize({ param($sender,$e); Resize-McpScrollableForm -Panel $sender })
    return [pscustomobject]@{Form=$dialog; Scroll=$scroll; Body=$body}
}

function Resize-McpScrollableForm {
    param($Panel)
    $body = $Panel.Tag
    if (-not $body) { return }
    $width = [Math]::Max(80,$Panel.ClientSize.Width - [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth - $body.Padding.Horizontal - 8)
    $body.SuspendLayout()
    try {
        foreach ($c in $body.Controls) {
            if ($c -is [System.Windows.Forms.FlowLayoutPanel] -or $c -is [System.Windows.Forms.Label]) {
                $c.MaximumSize = New-Object System.Drawing.Size($width,0)
            }
        }
    } finally { $body.ResumeLayout($true) }
}

function Add-McpFormRow {
    param($Layout,$Control)
    $index = $Layout.Body.RowCount
    $Layout.Body.RowCount = $index + 1
    [void]$Layout.Body.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    if ($Control -isnot [System.Windows.Forms.Label]) { $Control.Anchor = 'Left,Right' }
    $Control.TabIndex = $index
    $Layout.Body.Controls.Add($Control,0,$index)
}

function New-McpFormLabel {
    param([string]$Text)
    $c = New-Object System.Windows.Forms.Label
    $c.AutoSize = $true
    $c.Margin = New-Object System.Windows.Forms.Padding(3,4,3,4)
    $c.Text = $Text
    return $c
}

function New-McpButtonRow {
    $row = New-Object System.Windows.Forms.FlowLayoutPanel
    $row.AutoSize = $true
    $row.AutoSizeMode = 'GrowAndShrink'
    $row.WrapContents = $true
    $row.FlowDirection = 'LeftToRight'
    return $row
}

function Add-McpFormButton {
    param($Row,[string]$Text)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.AutoSize = $true
    $b.AutoSizeMode = 'GrowAndShrink'
    $b.MinimumSize = New-Object System.Drawing.Size(80,27)
    $b.TabIndex = $Row.Controls.Count
    $Row.Controls.Add($b)
    return $b
}

function New-McpDialogControls {
    param([string]$Origin,[string]$DataDir,[bool]$Configured,$DevinTarget)
    $provider = if ($DevinTarget) { 'Devin 専用' } else { 'Google/Gemini' }
    $layout = New-McpScrollableForm -Title "pcagent — $provider MCP 管理"
    $d = [pscustomobject]@{ Form=$layout.Form; Layout=$layout; Origin=$Origin; DataDir=$DataDir; Configured=$Configured; Busy=$false; ListValid=$false;
        DevinTarget=$DevinTarget; DevinStatus=$null; EnabledBox=$null; Apply=$null; Runtime=$null; NextAction=$null; Url=$null; ScopeNote=$null; List=$null; Detail=$null; Status=$null;
        Provision=$null; ClientId=$null; CopyUrl=$null; CopyClient=$null; Open=$null; CloseEnrollment=$null; Approve=$null; Deny=$null; Revoke=$null; Refresh=$null; Close=$null }
    if (-not $DevinTarget) {
        $d.EnabledBox = New-Object System.Windows.Forms.CheckBox
        $d.EnabledBox.Text = 'Gemini MCP を有効にする（停止中に変更）'
        $d.EnabledBox.AutoSize = $true
        $d.EnabledBox.Checked = $Configured
        Add-McpFormRow $layout $d.EnabledBox
        $d.EnabledBox.Add_CheckedChanged({ Update-McpDialogButtons })
    }
    if ($DevinTarget) {
        $d.NextAction = New-McpFormLabel '接続先を確認しています。'
        $d.NextAction.AccessibleName = '現在の状態と次にすること'
        Add-McpFormRow $layout $d.NextAction
    }
    $d.Runtime = New-McpFormLabel '稼働状態: 確認中'
    Add-McpFormRow $layout $d.Runtime
    if ($DevinTarget) {
        Add-McpFormRow $layout (New-McpFormLabel '1  このPCの接続情報をコピー')
        Add-McpFormRow $layout (New-McpFormLabel 'Server URL（Devinの HTTP 設定に入力）')
    }
    $d.Url = New-Object System.Windows.Forms.TextBox
    $d.Url.ReadOnly = $true
    $d.Url.Text = if ($Origin) { "$Origin/mcp" } else { 'Gemini 用の公開 URL 未確認' }
    $d.Url.AccessibleName = "$provider 用の公開 URL"
    Add-McpFormRow $layout $d.Url
    $prepare = New-McpButtonRow
    if ($DevinTarget) {
        $urlButtons = New-McpButtonRow
        $d.CopyUrl = Add-McpFormButton $urlButtons 'Server URL をコピー'
        $d.CopyUrl.Add_Click({ Invoke-McpDialogAction 'copy-url' })
        Add-McpFormRow $layout $urlButtons

        $d.ClientId = New-Object System.Windows.Forms.TextBox
        $d.ClientId.ReadOnly = $true
        $d.ClientId.AccessibleName = 'Devin 用の公開 OAuth Client ID'
        Add-McpFormRow $layout (New-McpFormLabel 'Client ID（OAuth credentials に入力）')
        Add-McpFormRow $layout $d.ClientId
        $d.Provision = Add-McpFormButton $prepare 'Client ID を作成'
        $d.Provision.Add_Click({ Invoke-McpDialogAction 'provision-devin-files' })
        $d.CopyClient = Add-McpFormButton $prepare 'Client ID をコピー'
        $d.CopyClient.Add_Click({ Invoke-McpDialogAction 'copy-client' })
        Add-McpFormRow $layout $prepare

        Add-McpFormRow $layout (New-McpFormLabel '2  DevinのWeb画面で設定を保存')
        $d.ScopeNote = New-McpFormLabel (@(
            'Customize → MCPs → Personal を開きます。'
            'すでに pcagent の個人用項目がある場合は編集し、古い Server URL と Client ID を入れ替えます。なければ + → New MCP。'
            '以前の接続試験がプラグインの場合、その項目は個人用フォームとは別です。まだ個人用項目がない場合だけ新規追加します。'
            'Transport: HTTP / Authentication: OAuth / Access: Personal'
            'Server URL と OAuth credentials の Client ID に 1 の値を入力。Client Secret は空欄。保存したらこの画面に戻ります。'
        ) -join [Environment]::NewLine)
        Add-McpFormRow $layout $d.ScopeNote
        Add-McpFormRow $layout (New-McpFormLabel '3  このPCで受付を開始して、Devinで Connect')
        Add-McpFormRow $layout (New-McpFormLabel '受付は5分間です。「受付中」を確認してから Devin 側の Connect を押してください。')
    } else {
        $d.ScopeNote = New-McpFormLabel '対象は Google/Gemini（HTTPS 443）です。Devin は別の接続先で、この画面では受付・承認できません。'
        Add-McpFormRow $layout $d.ScopeNote
        $d.Apply = Add-McpFormButton $prepare '設定保存'
        $d.Apply.Add_Click({ Invoke-McpDialogAction 'apply' })
        Add-McpFormRow $layout $prepare
    }

    $entry = New-McpButtonRow
    $d.Open = Add-McpFormButton $entry $(if ($DevinTarget) { '受付を開始（5分）' } else { 'Gemini 新規連携を受付' })
    $d.Open.Add_Click({ Invoke-McpDialogAction 'open' })
    $d.CloseEnrollment = Add-McpFormButton $entry '受付停止'
    $d.CloseEnrollment.Add_Click({ Invoke-McpDialogAction 'close' })
    $d.Refresh = Add-McpFormButton $entry '一覧更新'
    $d.Refresh.Add_Click({ Refresh-McpDialog })
    Add-McpFormRow $layout $entry
    if ($DevinTarget) {
        Add-McpFormRow $layout (New-McpFormLabel '4  依頼を選び、このPCで確認・承認')
        Add-McpFormRow $layout (New-McpFormLabel '元のブラウザと Request ID が一致する行を選択し、接続先・Callback・権限を確認。承認後は Devin に戻って接続を確認します。')
    }

    $d.List = New-Object System.Windows.Forms.ListView
    $d.List.Height = 120
    $d.List.View = 'Details'
    $d.List.FullRowSelect = $true
    $d.List.MultiSelect = $false
    $d.List.HideSelection = $false
    $d.List.AccessibleName = "$provider のリクエストと連携一覧"
    foreach ($col in @(@('状態',112),@('アプリ（自己申告）',142),@('ID',120),@('期限 UTC',167))) { [void]$d.List.Columns.Add([string]$col[0],[int]$col[1]) }
    $d.List.Add_SelectedIndexChanged({ if ($script:McpDialog -and -not $script:McpDialog.Busy) { Update-McpDialogButtons } })
    Add-McpFormRow $layout $d.List

    $d.Detail = New-Object System.Windows.Forms.TextBox
    $d.Detail.Height = 110
    $d.Detail.Multiline = $true
    $d.Detail.ReadOnly = $true
    $d.Detail.ScrollBars = 'Vertical'
    $d.Detail.AccessibleName = '選択したリクエストの ID・Callback・権限'
    Add-McpFormRow $layout $d.Detail

    $decision = New-McpButtonRow
    $d.Approve = Add-McpFormButton $decision '承認'
    $d.Approve.Add_Click({ Invoke-McpDialogAction 'approve' })
    $d.Deny = Add-McpFormButton $decision '拒否'
    $d.Deny.Add_Click({ Invoke-McpDialogAction 'deny' })
    $d.Revoke = Add-McpFormButton $decision 'Grant 失効'
    $d.Revoke.Add_Click({ Invoke-McpDialogAction 'revoke' })
    $d.Close = Add-McpFormButton $decision '閉じる'
    $d.Close.Add_Click({ if ($script:McpDialog -and -not $script:McpDialog.Busy) { $script:McpDialog.Form.Close() } })
    $layout.Form.CancelButton = $d.Close
    Add-McpFormRow $layout $decision

    $d.Status = New-McpFormLabel $(if ($DevinTarget) { '' } else { "$provider の受付は開始後5分間有効です。" })
    Add-McpFormRow $layout $d.Status
    foreach ($button in @($d.Provision,$d.CopyUrl,$d.CopyClient,$d.Apply,$d.Open,$d.CloseEnrollment,$d.Approve,$d.Deny,$d.Revoke)) {
        if ($button) { $button.Enabled = $false }
    }
    Resize-McpScrollableForm $layout.Scroll
    return $d
}

function New-DevinTargetPickerControls {
    param([object[]]$Targets = @(),[bool]$DiscoveryFailed)
    $Targets = if ($DiscoveryFailed) { @() } else { @($Targets | Where-Object { $_ -and $_.Origin -and $_.Listen }) }
    $layout = New-McpScrollableForm -Title 'pcagent — Devin をつなぐ：接続先を選択' -Height 300
    $list = New-Object System.Windows.Forms.ListBox
    $list.Height = 96
    $list.HorizontalScrollbar = $true
    $list.AccessibleName = '検証済みの Devin 専用接続先'
    $list.DisplayMember = 'Caption'
    foreach ($target in $Targets) {
        [void]$list.Items.Add([pscustomobject]@{ Caption="$($target.Origin)  [$($target.Listen)]"; Target=$target })
    }
    $hint = if ($DiscoveryFailed) {
        'このPCの接続先を確認できませんでした。専用リスナーの起動状態を確認し、画面を開き直してください。'
    } elseif ($Targets.Count -eq 0) {
        '使える Devin 専用の接続先が見つかりません。この画面からサービスを作成・公開することはできません。既存の専用リスナーの起動状態を確認してください。'
    } elseif ($Targets.Count -gt 1) {
        '接続先が複数あります。使う URL と待受先が分かる場合だけ1件選んでください。判断できない場合は閉じてください。'
    } else {
        'Devin 専用の接続先が1件見つかりました。表示された URL を確認し、「この接続先で次へ」を押してください。'
    }
    Add-McpFormRow $layout (New-McpFormLabel $hint)
    Add-McpFormRow $layout $list
    $row = New-McpButtonRow
    $choose = Add-McpFormButton $row 'この接続先で次へ'
    $choose.Enabled = $false
    $list.Add_SelectedIndexChanged({ $choose.Enabled = $list.SelectedIndex -ge 0 }.GetNewClosure())
    $choose.DialogResult = 'OK'
    if ($Targets.Count -eq 1) { $list.SelectedIndex = 0 }
    $cancel = Add-McpFormButton $row '閉じる'
    $cancel.DialogResult = 'Cancel'
    $layout.Form.CancelButton = $cancel
    Add-McpFormRow $layout $row
    Resize-McpScrollableForm $layout.Scroll
    return [pscustomobject]@{ Layout=$layout; List=$list; Choose=$choose; Close=$cancel }
}

function Show-DevinMcpTargetPicker {
    if ($script:McpDialog -or (Test-ServerActionBusy)) { return }
    $failed = $false
    $targets = @()
    try { $targets = @(Get-PcagentDevinTargets) } catch { $failed = $true }
    $picker = New-DevinTargetPickerControls -Targets $targets -DiscoveryFailed $failed
    $selected = $null
    try {
        if ($picker.Layout.Form.ShowDialog($form) -eq 'OK' -and $picker.List.SelectedIndex -ge 0) { $selected = $picker.List.SelectedItem.Target }
    } finally { $picker.Layout.Form.Dispose() }
    if ($selected) { Show-McpDialog -DevinTarget $selected }
}

function Show-McpDialog {
    param($DevinTarget)
    if ($script:McpDialog -or (Test-ServerActionBusy)) { return }
    if ($DevinTarget) {
        $d = New-McpDialogControls -Origin $DevinTarget.Origin -DataDir $DevinTarget.DataDir -DevinTarget $DevinTarget
    } else {
        $cfg = Get-PcagentConfig
        $view = if ($script:LastSnapshot) { $script:LastSnapshot.Mcp } else { $null }
        $origin = if ($view) { [string]$view.Origin } else { '' }
        $d = New-McpDialogControls -Origin $origin -DataDir $cfg['DATA_DIR'] -Configured ($cfg['MCP_ENABLED'] -eq 'true')
    }
    $dlg = $d.Form
    $timerMcp = New-Object System.Windows.Forms.Timer
    $timerMcp.Interval = if ($DevinTarget) { 4000 } else { 2000 }
    try {
        $script:McpDialog = $d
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