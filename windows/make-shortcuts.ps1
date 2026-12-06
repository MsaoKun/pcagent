# pcagent のショートカットを作る (アイコン付き)。
# 展開したフォルダでこのスクリプトを実行すると、デスクトップとこのフォルダに
# アイコン付きショートカットを作る。exe や msi は使わない。
# 起動用は pcagent.ico、鍵の更新用は pcagent-key.ico (オレンジの更新マーク)。
$root = $PSScriptRoot
$shell = New-Object -ComObject WScript.Shell
$ico = Join-Path $root 'pcagent.ico'
if (-not (Test-Path -LiteralPath $ico)) {
    Write-Host "pcagent.ico が見つからないため、アイコンなしで作ります。"
    $ico = ''
}
$icoKey = Join-Path $root 'pcagent-key.ico'
if (-not (Test-Path -LiteralPath $icoKey)) {
    $icoKey = $ico
}

function New-PcagentShortcut {
    param([string]$Path, [string]$Target, [string]$Description, [string]$Icon = '')
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath = $Target
    $lnk.WorkingDirectory = $root
    $useIcon = $Icon
    if ($useIcon -eq '') { $useIcon = $ico }
    if ($useIcon -ne '') { $lnk.IconLocation = $useIcon }
    $lnk.Description = $Description
    $lnk.Save()
    Write-Host "made: $Path"
}

$desktop = [Environment]::GetFolderPath('Desktop')
New-PcagentShortcut (Join-Path $desktop 'pcagent 起動.lnk') (Join-Path $root 'pcagent-gui.cmd') 'pcagent を起動する (GUI)'
New-PcagentShortcut (Join-Path $root 'pcagent 起動.lnk') (Join-Path $root 'pcagent-gui.cmd') 'pcagent を起動する (GUI)'
New-PcagentShortcut (Join-Path $root '鍵の更新.lnk') (Join-Path $root 'rotate-key.cmd') 'pcagent の鍵を更新する' $icoKey
Write-Host "done."
