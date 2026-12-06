# pcagent のショートカットを作る (アイコン付き)。
# 展開したフォルダでこのスクリプトを実行すると、デスクトップとこのフォルダに
# アイコン付きショートカットを作る。exe や msi は使わない。
$root = $PSScriptRoot
$shell = New-Object -ComObject WScript.Shell
$ico = Join-Path $root 'pcagent.ico'
if (-not (Test-Path -LiteralPath $ico)) {
    Write-Host "pcagent.ico が見つからないため、アイコンなしで作ります。"
    $ico = ''
}

function New-PcagentShortcut {
    param([string]$Path, [string]$Target, [string]$Description)
    $lnk = $shell.CreateShortcut($Path)
    $lnk.TargetPath = $Target
    $lnk.WorkingDirectory = $root
    if ($ico -ne '') { $lnk.IconLocation = $ico }
    $lnk.Description = $Description
    $lnk.Save()
    Write-Host "made: $Path"
}

$desktop = [Environment]::GetFolderPath('Desktop')
New-PcagentShortcut (Join-Path $desktop 'pcagent 起動.lnk') (Join-Path $root 'pcagent-gui.cmd') 'pcagent を起動する (GUI)'
New-PcagentShortcut (Join-Path $root 'pcagent 起動.lnk') (Join-Path $root 'pcagent-gui.cmd') 'pcagent を起動する (GUI)'
New-PcagentShortcut (Join-Path $root '鍵の更新.lnk') (Join-Path $root 'rotate-key.cmd') 'pcagent の鍵を更新する'
Write-Host "done."
