# rotate-key.ps1
# pcagent の鍵更新（コンソール版）。GUI の「鍵を更新」と同じ手順。
# 実行: rotate-key.cmd または powershell -ExecutionPolicy Bypass -File rotate-key.ps1
#
# 注意: Drive へ自動コピーはしません。Drive にコピーしてから
# 「Drive にコピーしましたか？」の質問に Y と答えると古い鍵を失効します。

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'pcagent-common.ps1')

function Write-Info { param([string]$Text) Write-Host $Text }
function Write-Err  { param([string]$Text) Write-Host $Text -ForegroundColor Red }

Write-Info '=== pcagent 鍵更新 ==='

# 期限を入力（既定: 今日+1年）
$default = (Get-Date).AddYears(1).ToString('yyyy-MM-dd')
$inputDate = Read-Host "新しい期限（yyyy-MM-dd、Enter で $default）"
if (-not $inputDate) { $inputDate = $default }

Write-Info ''
Write-Info '鍵を更新しています…'
$pending = Get-PcagentPendingRotation
if ($pending) {
    $r = [pscustomobject]@{ Ok=$true; OldCredentialId=$pending.OldId; NewCredentialId=$pending.NewId; Expires=$pending.Expires; RotationConfig=$pending.RotationConfig; Message='前回の鍵更新を再開します'; DriveCopyMessage='vm-keys の中身を Drive にコピーしてください' }
} else { $r = Update-PcagentKey -NewExpiresDate $inputDate.Trim() }
if (-not $r.Ok) {
    Write-Err $r.Message
    Write-Info '古い鍵はそのままです。'
    exit 1
}

Write-Info ''
Write-Info $r.Message
Write-Info ''
Write-Info $r.DriveCopyMessage
Write-Info ''

# Drive にコピー済みか確認してから失効する
$answer = Read-Host 'Drive にコピーしましたか？ (Y/N)'
if ($answer -notmatch '^\s*[Yy]([Ee][Ss])?\s*$') {
    Write-Info '失効をスキップしました。Drive にコピー後、再度 rotate-key を実行するか GUI の「コピー完了・古い鍵を失効」を使ってください。'
    Write-Info '（古い鍵は失効していません）'
    exit 0
}

# 確認できる場合は確認する（KEY_FOLDER に client.key があれば照合）
$newId = $r.NewCredentialId
$oldId = $r.OldCredentialId
$cfg = Get-PcagentConfig
if (-not $oldId -or -not $newId -or $oldId -eq $newId -or -not (Test-PcagentRotationTarget -Config $cfg -RotationConfig $r.RotationConfig)) {
    Write-Err '登録時の設定または鍵 ID が一致しないため失効しません。'
    exit 1
}
$chk = Test-PcagentDriveKey -ExpectedKeyId $newId -Config $cfg
if ($chk.Verified) {
    Write-Info 'Drive の鍵を確認しました（ID 一致）。'
} elseif ($chk.Missing) {
    # 到達できない場合: ユーザーの回答（Y）を信じる（すでに上プロンプトで確認済み）
    Write-Info "注意: Drive の鍵フォルダを直接確認できませんでした（$($chk.Message)）。あなたの回答にもとづいて失効します。"
} else {
    Write-Err "失効しませんでした: $($chk.Message)"
    Write-Info 'Drive の client.key / token が新しいものと一致することを確認して、再度実行してください。'
    Write-Info '（古い鍵は失効していません）'
    exit 1
}

$res = Revoke-PcagentOldKey -OldKeyId $oldId -NewKeyId $newId -Config $cfg -RotationConfig $r.RotationConfig
if (-not $res.Ok) {
    Write-Err "古い鍵（$oldId）の失効に失敗しました: $($res.Message)"
    exit 1
}

# .old ファイルを削除
foreach ($name in @('client.key.old', 'token.old')) {
    $f = Join-Path $cfg['KEY_DIR'] $name
    if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
}

Write-Info ''
Write-Info "完了しました。新しい鍵ID: $newId（期限 $($r.Expires)）、古い鍵（$oldId）を失効しました。"
exit 0