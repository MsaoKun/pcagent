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
$script:KeyInfo = Read-KeyInfo
$script:LastNewKeyId = ''      # 「鍵を更新」で成功した新しいID（失効確認の対象）
$script:LastOldKeyId = ''      # 更新前の古いID
$script:RevokeArmed = $false   # 「コピー完了・古い鍵を失効」が有効か

# ---------------------------------------------------------------- ウィンドウ
$form = New-Object System.Windows.Forms.Form
$form.Text = 'pcagent'
$form.ClientSize = New-Object System.Drawing.Size(540, 600)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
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
    try {
        $text = Get-HandoffText
        [System.Windows.Forms.Clipboard]::SetText($text)
        Set-Status 'コピーしました'
    } catch {
        Set-Status "コピーに失敗しました: $($_.Exception.Message)"
        [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'pcagent', 'OK', 'Error')
    }
})
$form.Controls.Add($btnCopy)
$script:rowY += 36

# ================================================================ 接続履歴
Add-SectionLabel '接続履歴'
$lblConnHint = New-Object System.Windows.Forms.Label
$lblConnHint.Text = 'いつもは Gemini の VM から 1 個だけのはず。見覚えのない IP が出たら停止ボタンで止めてください。'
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
$txtConnections.WordWrap = $false
$txtConnections.BackColor = [System.Drawing.Color]::White
$txtConnections.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtConnections.Location = New-Object System.Drawing.Point(24, $script:rowY)
$txtConnections.Size = New-Object System.Drawing.Size(492, 110)
$form.Controls.Add($txtConnections)
$script:rowY += 118

# ================================================================ サーバー
Add-SectionLabel 'サーバー'
$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '起動'
$btnStart.Location = New-Object System.Drawing.Point(24, $script:rowY)
$btnStart.Size = New-Object System.Drawing.Size(100, 28)
$btnStart.Add_Click({
    Set-Status 'サーバーを起動しています…'
    $btnStart.Enabled = $false
    try {
        $r = Start-PcagentServer
        Set-Status $r.Message
    } catch {
        Set-Status "起動に失敗しました: $($_.Exception.Message)"
    } finally {
        Refresh-Status
    }
})
$form.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '停止'
$btnStop.Location = New-Object System.Drawing.Point(134, $script:rowY)
$btnStop.Size = New-Object System.Drawing.Size(100, 28)
$btnStop.Add_Click({
    Set-Status 'サーバーを停止しています…'
    $btnStop.Enabled = $false
    try {
        $r = Stop-PcagentServer
        Set-Status $r.Message
    } catch {
        Set-Status "停止に失敗しました: $($_.Exception.Message)"
    } finally {
        Refresh-Status
    }
})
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
    $btnRotate.Enabled = $false
    try {
        $dateStr = $dtpExpiry.Value.ToString('yyyy-MM-dd')
        Set-Status '鍵を更新しています…'
        $r = Update-PcagentKey -NewExpiresDate $dateStr
        if ($r.Ok) {
            $script:LastNewKeyId = $r.NewCredentialId
            $script:LastOldKeyId = $r.OldCredentialId
            $script:RevokeArmed = $true
            $btnRevoke.Enabled = $true
            $script:KeyInfo = Read-KeyInfo
            Set-Status $r.Message
            Add-StatusLine $r.DriveCopyMessage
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
    $btnRevoke.Enabled = $false
    try {
        $newId = $script:LastNewKeyId
        $oldId = $script:LastOldKeyId
        if (-not $newId -or -not $oldId) {
            Set-Status '失効対象の鍵IDが登録されていません'
            return
        }
        $verified = $false
        $chk = Test-PcagentDriveKey -ExpectedKeyId $newId
        if ($chk.Verified) {
            $verified = $true
        } elseif ($chk.Message -match '見つかりません|ありません') {
            # Drive に到達できない場合は確認ダイアログ
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "Drive の鍵フォルダを確認できませんでした。`r`nDrive にコピーしましたか？",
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
        $pcagent = Get-ExePath 'pcagent.exe'
        $r = Invoke-Captured -FilePath $pcagent -ArgumentList @('admin', 'revoke', $oldId)
        if ($r.ExitCode -ne 0) {
            Set-Status "古い鍵の失効に失敗しました: $($r.Error)$($r.Output)"
            return
        }
        # .old ファイルを消して完了
        $keyDir = $script:Config['KEY_DIR']
        foreach ($name in @('client.key.old', 'token.old')) {
            $f = Join-Path $keyDir $name
            if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
        $script:LastNewKeyId = ''
        $script:LastOldKeyId = ''
        $script:RevokeArmed = $false
        Set-Status "完了しました。古い鍵（$oldId）を失効し、古い鍵ファイルを削除しました"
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
$lblFolderCap.Text = '鍵フォルダ:'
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
$btnSaveSettings.Text = '保存'
$btnSaveSettings.Location = New-Object System.Drawing.Point(150, $script:rowY)
$btnSaveSettings.Size = New-Object System.Drawing.Size(100, 26)
$btnSaveSettings.Add_Click({
    try {
        $cfg = Get-PcagentConfig
        $cfg['KEY_FOLDER'] = $txtKeyFolder.Text.Trim()
        Set-PcagentConfigFile -Config $cfg
        $script:Config = Get-PcagentConfig
        Set-Status "設定を保存しました: $(Get-SettingsPath)"
    } catch {
        Set-Status "設定の保存に失敗しました: $($_.Exception.Message)"
    }
    Refresh-Status
})
$form.Controls.Add($btnSaveSettings)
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
$script:rowY += 30

# ================================================================ メッセージ欄
$messages = New-Object System.Windows.Forms.TextBox
$messages.Multiline = $true
$messages.ReadOnly = $true
$messages.ScrollBars = 'Vertical'
$messages.WordWrap = $false
$messages.BackColor = [System.Drawing.Color]::White
$messages.Location = New-Object System.Drawing.Point(12, $script:rowY)
$messages.Size = New-Object System.Drawing.Size(516, (600 - $script:rowY - 12))
$messages.Anchor = [System.Windows.Forms.AnchorStyles]::Top -bor [System.Windows.Forms.AnchorStyles]::Bottom -bor [System.Windows.Forms.AnchorStyles]::Left -bor [System.Windows.Forms.AnchorStyles]::Right
$form.Controls.Add($messages)

# ================================================================ 状態表示関数
function Set-Status {
    param([string]$Text)
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $messages.AppendText("[$stamp] $Text`r`n")
}
function Add-StatusLine {
    param([string]$Text)
    $messages.AppendText("$Text`r`n")
}

# 接続情報・鍵・パスのラベル更新
function Refresh-Status {
    $script:KeyInfo = Read-KeyInfo
    $url = Get-FunnelUrl
    if ($url) { $lblUrl.Text = $url }
    else {
        $lblUrl.Text = '（Tailscale のマシン名から自動で入ります。入らない場合は手で入力してください）'
    }
    if ($script:KeyInfo['CREDENTIAL_ID']) {
        $lblKeyId.Text = $script:KeyInfo['CREDENTIAL_ID']
        $lblExpires.Text = $script:KeyInfo['EXPIRES']
    } else {
        $lblKeyId.Text = '未設定（初期設定を実行してください）'
        $lblExpires.Text = ''
    }
    $serverRunning = Get-PcagentServerRunning
    if ($serverRunning) { $lblServer.Text = '起動中' }
    elseif (Get-PcagentProcessRunning) { $lblServer.Text = '確認中（status 応答なし）' }
    else { $lblServer.Text = '停止中' }
    # 起動中は「起動」を、停止中は「停止」を押せなくする
    $btnStart.Enabled = -not $serverRunning
    $btnStop.Enabled = $serverRunning
    $fs = Get-TailscaleFunnelState
    switch ($fs) {
        'on'      { $lblFunnel.Text = 'オン' }
        'off'     { $lblFunnel.Text = 'オフ' }
        default   { $lblFunnel.Text = '不明' }
    }
    $lblKeyInfo.Text = if ($script:KeyInfo['CREDENTIAL_ID']) { "$($script:KeyInfo['CREDENTIAL_ID'])（期限 $($script:KeyInfo['EXPIRES'])）" } else { '未設定（初期設定を実行してください）' }
    $lblKeyDir.Text  = "ローカルの鍵フォルダ: $($script:Config['KEY_DIR'])"
    $lblInstallDir.Text = "インストール先: $($script:Config['INSTALL_DIR'])"
    # 接続履歴（監査ログの集計）。失敗しても状態表示は止めない。
    try {
        $conns = @(Get-PcagentConnections)
        $txtConnections.Lines = $conns
        $txtConnections.SelectionStart = 0
        $txtConnections.ScrollToCaret()
    } catch {
        $txtConnections.Lines = @('接続履歴を読み取れませんでした')
    }
}

# ================================================================ 初回チェック
function Invoke-FirstRunIfNeeded {
    if (Get-PcagentIsFirstRun) {
        Set-Status '初回起動を検出しました。初期設定（データ作成・鍵の登録）を実行します…'
        $r = Initialize-Pcagent
        if ($r.Ok) {
            Set-Status $r.Message
        } else {
            Set-Status "初期設定に失敗しました: $($r.Message)"
            [void][System.Windows.Forms.MessageBox]::Show($r.Message, 'pcagent 初期設定', 'OK', 'Error')
        }
    }
}

# ================================================================ 起動
Refresh-Status
Invoke-FirstRunIfNeeded
Refresh-Status

[void]$form.ShowDialog()
$form.Dispose()