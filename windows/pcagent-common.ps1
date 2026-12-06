# pcagent-common.ps1
# GUI（pcagent-gui.ps1）とコンソール（rotate-key.ps1）の共通関数。
# 直接実行せず、dot-source で読み込む前提（UI は含めない）。
# 使い方: . (Join-Path $PSScriptRoot 'pcagent-common.ps1')

# ---------------------------------------------------------------- 定義
$script:PcagentDefaultListen = '127.0.0.1:18787'

# テキストファイルを行配列で読む。UTF-8（BOM あり・なし）と Shift_JIS（CP932）の
# どちらでも読める（BOM があれば UTF-8、無ければ UTF-8 として厳密に読んで
# 失敗したらシステム既定のエンコーディングにフォールバック）。
function Read-TextLines {
    param([Parameter(Mandatory = $true)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $text = $null
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $text = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    } else {
        try {
            $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
            $text = $utf8Strict.GetString($bytes)
        } catch {
            $text = [System.Text.Encoding]::Default.GetString($bytes)
        }
    }
    # 先頭の BOM（U+FEFF）があれば1文字除く。StartsWith([char]...) は
    # PowerShell 5.1 で誤って True を返すことがあるため、文字コードで直接比べる。
    if ($text.Length -gt 0 -and [int][char]$text[0] -eq 0xFEFF) { $text = $text.Substring(1) }
    return @($text -split "`r?`n")
}

# ---------------------------------------------------------------- 設定
function Get-ScriptRoot {
    if ($PSScriptRoot) { return $PSScriptRoot }
    return (Get-Location).Path
}

function Get-SettingsPath {
    return (Join-Path (Get-ScriptRoot) 'pcagent-settings.txt')
}

# スクリプトのフォルダ基準でパスを解決する。相対パスはスクリプトのフォルダ起点。
function Resolve-ScriptPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-ScriptRoot) $Path))
}

# pcagent-settings.txt を 1 パス 1 行で読む。無ければ既定値でファイルを作る。
# 古い項目名（KEY_FOLDER / DATA_DIR / INSTALL_DIR / LISTEN）もそのまま読む。
function Get-PcagentConfig {
    $root = Get-ScriptRoot
    $defaults = [ordered]@{
        INSTALL_DIR = $root
        DATA_DIR    = (Join-Path $root 'data')
        KEY_DIR     = (Join-Path $root 'keys')
        KEY_FOLDER  = 'pcagent-keys'
        LISTEN      = $script:PcagentDefaultListen
        FUNNEL_URL  = ''
    }
    $cfg = @{}
    foreach ($k in $defaults.Keys) { $cfg[$k] = [string]$defaults[$k] }

    $path = Get-SettingsPath
    if (Test-Path -LiteralPath $path) {
        $lines = @()
        try { $lines = @(Read-TextLines -Path $path) }
        catch { $lines = @() }
        foreach ($line in $lines) {
            $t = ($line -replace '#.*$', '').Trim()
            if (-not $t) { continue }
            $idx = $t.IndexOf('=')
            if ($idx -lt 1) { continue }
            $key = $t.Substring(0, $idx).Trim().ToUpperInvariant()
            $val = $t.Substring($idx + 1).Trim().Trim('"').Trim()
            if (-not $val) { continue }
            switch ($key) {
                'INSTALL_DIR' { $cfg['INSTALL_DIR'] = $val }
                'DATA_DIR'    { $cfg['DATA_DIR']    = $val }
                'KEY_DIR'     { $cfg['KEY_DIR']     = $val }
                'KEY_FOLDER'  { $cfg['KEY_FOLDER']  = $val }
                'LISTEN'      { $cfg['LISTEN']      = $val }
                'FUNNEL_URL'  { $cfg['FUNNEL_URL']  = $val }
            }
        }
        # 保存済みの相対パスはスクリプトのフォルダ基準で解決する
        $cfg['INSTALL_DIR'] = Resolve-ScriptPath $cfg['INSTALL_DIR']
        $cfg['DATA_DIR']    = Resolve-ScriptPath $cfg['DATA_DIR']
        $cfg['KEY_DIR']     = Resolve-ScriptPath $cfg['KEY_DIR']
        $cfg['KEY_FOLDER']  = Resolve-ScriptPath $cfg['KEY_FOLDER']
    }
    else {
        Initialize-PcagentConfigFile
    }
    return $cfg
}

# 起動時に設定ファイルが無く、既定値で作る（Get-PcagentConfig から呼ばれる。再帰しない）
function Initialize-PcagentConfigFile {
    $path = Get-SettingsPath
    if (Test-Path -LiteralPath $path) { return }
    $root = Get-ScriptRoot
    $order = @(
        @('INSTALL_DIR', $root),
        @('DATA_DIR', (Join-Path $root 'data')),
        @('KEY_DIR', (Join-Path $root 'keys')),
        @('KEY_FOLDER', 'pcagent-keys'),
        @('LISTEN', $script:PcagentDefaultListen),
        @('FUNNEL_URL', '')
    )
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# pcagent 設定ファイル（1行に1項目: KEY=VALUE、# でコメント）')
    [void]$sb.AppendLine('# 相対パスは、このスクリプトのあるフォルダを基準にします。')
    [void]$sb.AppendLine('# 変更したあと pcagent-gui.ps1 を再起動してください。')
    foreach ($pair in $order) {
        [void]$sb.AppendLine("$($pair[0])=$($pair[1])")
    }
    [System.IO.File]::WriteAllText($path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
}

# 設定を pcagent-settings.txt に書く。既定値のコメント行も一緒に書く。
function Set-PcagentConfigFile {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [switch]$WriteDefaults
    )
    $path = Get-SettingsPath
    $sb = New-Object System.Text.StringBuilder
    if ($WriteDefaults) {
        [void]$sb.AppendLine('# pcagent 設定ファイル（1行に1項目: KEY=VALUE、# でコメント）')
        [void]$sb.AppendLine('# 相対パスは、このスクリプトのあるフォルダを基準にします。')
        [void]$sb.AppendLine('# 変更したあと pcagent-gui.ps1 を再起動してください。')
    }
    $order = @('INSTALL_DIR', 'DATA_DIR', 'KEY_DIR', 'KEY_FOLDER', 'LISTEN', 'FUNNEL_URL')
    $root = Get-ScriptRoot
    foreach ($k in $order) {
        if ($Config.ContainsKey($k)) {
            $v = [string]$Config[$k]
            # スクリプトのフォルダ配下のパスは相対形で書く（フォルダごと移動しても動くため）
            if ($k -in @('INSTALL_DIR', 'DATA_DIR', 'KEY_DIR') -and $v) {
                if ($v -eq $root) { $v = '.' }
                elseif ($v.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $v = $v.Substring($root.Length + 1)
                }
            }
            [void]$sb.AppendLine("$k=$v")
        }
    }
    [System.IO.File]::WriteAllText($path, $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
}

# ---------------------------------------------------------------- 実行ヘルパー
# 隠しウィンドウで実行して Output を受け取る。ExitCode / Output / Error を返す。
function Invoke-Captured {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$WorkingDirectory = $null
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    if ($ArgumentList) {
        # .NET Framework（PowerShell 5.1）には ProcessStartInfo.ArgumentList が無いため、
        # Arguments 文字列を組み立てる（空白・引用符を含む引数はダブルクォートで囲む）
        $quoted = foreach ($a in $ArgumentList) {
            if ($a -match '[\s"]') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
        }
        $psi.Arguments = ($quoted -join ' ')
    }
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output   = $stdout
        Error    = $stderr
    }
}

function Get-ExePath {
    param([Parameter(Mandatory = $true)][string]$Name)
    return (Join-Path (Get-ScriptRoot) $Name)
}

# ---------------------------------------------------------------- key-info.txt
function Get-KeyInfoPath {
    $cfg = Get-PcagentConfig
    return (Join-Path $cfg['KEY_DIR'] 'key-info.txt')
}

# key-info.txt を読む。戻り値: CREDENTIAL_ID / EXPIRES
function Read-KeyInfo {
    $path = Get-KeyInfoPath
    $info = [ordered]@{ CREDENTIAL_ID = ''; EXPIRES = '' }
    if (-not (Test-Path -LiteralPath $path)) { return $info }
    $lines = @()
    try { $lines = @(Read-TextLines -Path $path) } catch { $lines = @() }
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -match '^CREDENTIAL_ID\s*=\s*(.+)$') { $info['CREDENTIAL_ID'] = $Matches[1].Trim() }
        if ($t -match '^EXPIRES\s*=\s*(.+)$')       { $info['EXPIRES']       = $Matches[1].Trim() }
    }
    return $info
}

function Write-KeyInfo {
    param(
        [Parameter(Mandatory = $true)][string]$CredentialId,
        [Parameter(Mandatory = $true)][string]$Expires
    )
    $dir = (Get-PcagentConfig)['KEY_DIR']
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $path = Get-KeyInfoPath
    $text = "CREDENTIAL_ID=$CredentialId`nEXPIRES=$Expires`n"
    [System.IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- サーバー状態
function Get-PcagentProcessRunning {
    $procs = @(Get-Process -Name 'pcagent' -ErrorAction SilentlyContinue)
    return ($procs.Count -gt 0)
}

# ローカルのサーバーが HTTP に応答するか（認証なしで 401 等の応答が返れば起動中とみなす）。
# 鍵ファイルが無くても判定できるため、状態表示と起動確認はこれを使う。
function Test-PcagentHttpAlive {
    param([string]$Listen = '127.0.0.1:18787')
    try {
        $req = [System.Net.WebRequest]::Create("http://$Listen/v1/status")
        $req.Method = 'POST'
        $req.ContentType = 'application/json'
        $req.Timeout = 3000
        $bytes = [System.Text.Encoding]::UTF8.GetBytes('{}')
        $req.ContentLength = $bytes.Length
        $stream = $req.GetRequestStream()
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Close()
        try {
            $resp = $req.GetResponse()
            $resp.Close()
            return $true
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) { return $true }
            return $false
        }
    } catch { return $false }
}

function Test-PcagentLocalStatus {
    $cfg = Get-PcagentConfig
    return (Test-PcagentHttpAlive -Listen $cfg['LISTEN'])
}

function Get-PcagentServerRunning {
    # 起動中 = pcagent.exe プロセスが存在し、ローカルの status 呼び出しが成功
    return ((Get-PcagentProcessRunning) -and (Test-PcagentLocalStatus))
}

# tailscale funnel status を読む。成功すると 'on' / 'off'、失敗すると 'unknown'
function Get-TailscaleFunnelState {
    $ts = (Get-Command tailscale -ErrorAction SilentlyContinue)
    if (-not $ts) { return 'unknown' }
    try {
        $out = (& tailscale funnel status 2>$null | Out-String)
        if ($LASTEXITCODE -ne 0) { return 'unknown' }
    } catch { return 'unknown' }
    if ($out -match '(?im)^\s*(?:is|:\s*)?off\b') { return 'off' }
    if ($out -match '(?im)no serve config') { return 'off' }
    if ($out -match '(?im)\b(on|enabled|running|serving)\b') { return 'on' }
    return 'unknown'
}

# tailscale status --json の Self.DNSName から https://<dns>/ を作る。
# 取れなければ空文字。
function Get-FunnelUrl {
    $cfg = Get-PcagentConfig
    if ($cfg['FUNNEL_URL']) { return $cfg['FUNNEL_URL'] }
    $ts = (Get-Command tailscale -ErrorAction SilentlyContinue)
    if (-not $ts) { return '' }
    try {
        $json = (& tailscale status --json 2>$null | Out-String)
        if ($LASTEXITCODE -ne 0) { return '' }
        $obj = $json | ConvertFrom-Json
        $dns = ''
        if ($obj.PSObject.Properties['Self']) { $dns = [string]$obj.Self.DNSName }
        $dns = $dns.TrimEnd('.')
        if (-not $dns) { return '' }
        return "https://$dns/"
    } catch { return '' }
}

# ---------------------------------------------------------------- サーバー起動・停止
function Start-PcagentServer {
    # 戻り値: [pscustomobject]@{ Ok; Message }
    $cfg = Get-PcagentConfig
    $pcagent = Get-ExePath 'pcagent.exe'
    $pcctl   = Get-ExePath 'pcctl.exe'
    if (-not (Test-Path -LiteralPath $pcagent)) {
        return [pscustomobject]@{ Ok = $false; Message = "pcagent.exe が見つかりません: $pcagent" }
    }
    if (-not (Test-Path -LiteralPath $cfg['DATA_DIR'])) {
        [void](New-Item -ItemType Directory -Path $cfg['DATA_DIR'] -Force)
    }

    # 1) Funnel を開く（失敗してもサーバーは起動試行する）
    $ts = (Get-Command tailscale -ErrorAction SilentlyContinue)
    if ($ts) {
        try {
            & tailscale funnel --https=443 --bg $cfg['LISTEN'] 2>&1 | Out-Null
        } catch {
            # Funnel の失敗は致命ではない。続行して警告として返す
        }
    }

    # 2) pcagent.exe を隠しウィンドウで起動
    $serveArgs = @(
        'serve',
        '--data-dir',  $cfg['DATA_DIR'],
        '--listen',    $cfg['LISTEN'],
        '--install-dir', $cfg['INSTALL_DIR'],
        '--timeout',   '300',
        '--max-jobs',  '4'
    )
    try {
        Start-Process -FilePath $pcagent -ArgumentList $serveArgs -WindowStyle Hidden
    } catch {
        return [pscustomobject]@{ Ok = $false; Message = "pcagent.exe の起動に失敗しました: $($_.Exception.Message)" }
    }

    # 3) HTTP で疎通確認（最大10秒ほど待つ。認証は不要で、応答が返れば起動中）
    $ok = $false
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Seconds 1
        if (Test-PcagentHttpAlive -Listen $cfg['LISTEN']) { $ok = $true; break }
    }
    if ($ok) {
        return [pscustomobject]@{ Ok = $true; Message = 'サーバーを起動しました（接続確認 OK）' }
    }
    return [pscustomobject]@{ Ok = $true; Message = 'サーバーを起動しました（接続確認は取れていません。少し待ってから確認してください）' }
}

function Stop-PcagentServer {
    $msgs = @()
    try {
        $out = (& taskkill /IM pcagent.exe /F 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) { $msgs += 'pcagent.exe の停止: 実行されていません（動いていない可能性）' }
    } catch {
        $msgs += "pcagent.exe の停止に失敗: $($_.Exception.Message)"
    }
    $ts = (Get-Command tailscale -ErrorAction SilentlyContinue)
    if ($ts) {
        try {
            & tailscale funnel --https=443 off 2>&1 | Out-Null
            $msgs += 'Funnel をオフにしました'
        } catch {
            $msgs += "Funnel のオフに失敗: $($_.Exception.Message)"
        }
    } else {
        $msgs += 'tailscale が見つからないため Funnel の停止をスキップしました'
    }
    return [pscustomobject]@{ Ok = $true; Message = ($msgs -join ' / ') }
}

# ---------------------------------------------------------------- 接続履歴（監査ログ）
# audit.jsonl を集計して、IPごとの「件数 / 最終接続時刻 / 鍵ID」を出す。
# 表示行（文字列配列）を返す。ログが無い・空なら 1 行目だけ案内メッセージ。
# client_ip が無い古いエントリは remote_addr の IP にフォールバックする。
function Get-PcagentConnections {
    $cfg = Get-PcagentConfig
    $path = Join-Path $cfg['DATA_DIR'] 'audit.jsonl'
    if (-not (Test-Path -LiteralPath $path)) {
        return @('まだ記録がありません')
    }

    # IP -> @{ Count; Last; Keys(hashtable of keyID -> $true) }
    $stats = @{}
    $order = @()   # 初出順（同件数のとき安定して並べるため）
    try {
        $lines = @(Read-TextLines -Path $path)
    } catch {
        return @('監査ログを読めませんでした')
    }

    foreach ($line in $lines) {
        $t = $line.Trim()
        if (-not $t) { continue }
        $obj = $null
        try { $obj = $t | ConvertFrom-Json } catch { continue }  # 壊れた行は読み飛ばす
        if (-not $obj) { continue }

        # client_ip が無ければ remote_addr の IP（コロン前）を使う
        $ip = ''
        $hasCIP = $false
        if ($obj.PSObject.Properties['client_ip']) { $hasCIP = $true }
        if ($hasCIP -and $obj.client_ip) {
            $ip = [string]$obj.client_ip
        }
        elseif (-not $hasCIP -and $obj.PSObject.Properties['remote_addr'] -and $obj.remote_addr) {
            $ra = [string]$obj.remote_addr
            # IPv6（[::1]:port）と IPv4（ip:port）の両方に対応
            if ($ra -match '^\[(.+)\]:\d+$') { $ip = $Matches[1] }
            elseif ($ra -match '^([^:]+):\d+$') { $ip = $Matches[1] }
            else { $ip = $ra }
        }
        if (-not $ip) { continue }

        $keyId = ''
        if ($obj.PSObject.Properties['key_id'] -and $obj.key_id) { $keyId = [string]$obj.key_id }
        $timeStr = ''
        if ($obj.PSObject.Properties['time'] -and $obj.time) { $timeStr = [string]$obj.time }

        if (-not $stats.ContainsKey($ip)) {
            $stats[$ip] = @{ Count = 0; Last = ''; Keys = @{} }
            $order += $ip
        }
        # note: $rec is read fresh each iteration; $stats[$ip]++ has a known
        # PowerShell gotcha, so the count is incremented explicitly.
        $stats[$ip].Count++
        if ($timeStr -and $timeStr -gt $stats[$ip].Last) { $stats[$ip].Last = $timeStr }
        if ($keyId) { $stats[$ip].Keys[$keyId] = $true }
    }

    if ($order.Count -eq 0) {
        return @('まだ記録がありません')
    }

    # 新しい順（最終接続時刻の降順）。時刻の比較は ISO 8601 文字列で可能。
    $sorted = @($order | Sort-Object { $stats[$_].Last } -Descending | Select-Object -First 20)

    $out = @()
    foreach ($ip in $sorted) {
        $rec = $stats[$ip]
        $keys = ''
        if ($rec.Keys.Count -gt 0) { $keys = ($rec.Keys.Keys | Select-Object -First 3) -join ', ' }
        else { $keys = '（鍵IDなし）' }
        $last = $rec.Last
        if (-not $last) { $last = '時刻不明' }
        $out += ("{0}  件数 {1}  最終 {2}  鍵ID {3}" -f $ip, $rec.Count, $last, $keys)
    }
    return $out
}

# ---------------------------------------------------------------- 初期化
function Get-PcagentIsFirstRun {
    # data が無い、または key-info.txt が無い ＝ 初回
    $cfg = Get-PcagentConfig
    $hasData = Test-Path -LiteralPath $cfg['DATA_DIR']
    $hasKey  = Test-Path -LiteralPath (Get-KeyInfoPath)
    return (-not $hasData -or -not $hasKey)
}

function Initialize-Pcagent {
    # 初回セットアップ。成功すると $true とメッセージ。
    $cfg = Get-PcagentConfig
    $pcagent = Get-ExePath 'pcagent.exe'
    $pcctl   = Get-ExePath 'pcctl.exe'
    if (-not (Test-Path -LiteralPath $pcagent)) { return [pscustomobject]@{ Ok = $false; Message = "pcagent.exe が見つかりません: $pcagent" } }
    if (-not (Test-Path -LiteralPath $pcctl))   { return [pscustomobject]@{ Ok = $false; Message = "pcctl.exe が見つかりません: $pcctl" } }

    $defaultExpires = (Get-Date).AddYears(1).ToString('yyyy-MM-dd')
    $init = Invoke-InitializePcagentInternal -Config $cfg -Expires $defaultExpires
    return $init
}

function Invoke-InitializePcagentInternal {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][string]$Expires
    )
    $pcagent = Get-ExePath 'pcagent.exe'
    $pcctl   = Get-ExePath 'pcctl.exe'

    # 1) admin init
    if (-not (Test-Path -LiteralPath $Config['DATA_DIR'])) {
        [void](New-Item -ItemType Directory -Path $Config['DATA_DIR'] -Force)
    }
    $r = Invoke-Captured -FilePath $pcagent -ArgumentList @('admin', 'init', '--data-dir', $Config['DATA_DIR'])
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Message = "admin init に失敗しました: $($r.Error)$($r.Output)" }
    }

    # 2) gen-key
    $keyDir = $Config['KEY_DIR']
    if (-not (Test-Path -LiteralPath $keyDir)) { [void](New-Item -ItemType Directory -Path $keyDir -Force) }
    $r = Invoke-Captured -FilePath $pcctl -ArgumentList @('gen-key', '--out', $keyDir)
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Message = "gen-key に失敗しました: $($r.Error)$($r.Output)" }
    }
    $credId = ''
    if ($r.Output -match 'credential_id after registration:\s*([A-Za-z0-9]+)') {
        $credId = $Matches[1]
    }
    # gen-key は登録前の ID を出す場合があるので、add-key の出力でも拾う

    # 3) add-key
    $pubKey = Join-Path $keyDir 'client.pub'
    $tokenFile = Join-Path $keyDir 'token'
    if (-not (Test-Path -LiteralPath $pubKey)) {
        return [pscustomobject]@{ Ok = $false; Message = "鍵ファイルが見つかりません: $pubKey" }
    }
    if (-not (Test-Path -LiteralPath $tokenFile)) {
        return [pscustomobject]@{ Ok = $false; Message = "トークンファイルが見つかりません: $tokenFile" }
    }
    $r = Invoke-Captured -FilePath $pcagent -ArgumentList @(
        'admin', 'add-key',
        '--data-dir', $Config['DATA_DIR'],
        '--pub-key',  $pubKey,
        '--token-file', $tokenFile,
        '--expires',  "${Expires}T00:00:00Z"
    )
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Message = "add-key に失敗しました: $($r.Error)$($r.Output)" }
    }
    if (-not $credId -and $r.Output -match 'credential_id[^:]*:\s*([A-Za-z0-9]+)') {
        $credId = $Matches[1]
    }
    if (-not $credId) {
        return [pscustomobject]@{ Ok = $false; Message = 'credential_id を出力から取得できませんでした' }
    }

    # 4) key-info.txt
    Write-KeyInfo -CredentialId $credId -Expires $Expires

    # 5) 案内メッセージ
    $keyFolder = $Config['KEY_FOLDER']
    $msg = @"
初期設定が完了しました（鍵ID: $credId、期限 $Expires）。

次の手順:
1. client.key と token を $keyDir から Google Drive の鍵フォルダ（$keyFolder）にコピーしてください。
2. 接続する側で /tmp/pcctl にコピーして pcctl で接続できます。
"@
    return [pscustomobject]@{ Ok = $true; Message = $msg }
}

# ---------------------------------------------------------------- 鍵更新フロー
# GUI の「鍵を更新」とコンソール rotate-key.ps1 の共通実装。
# 返すもの: [pscustomobject]@{
#   Ok, NewCredentialId, Expires, Message,
#   DriveCopyMessage   # 「Drive にコピーしてください…」の画面文言
# }
function Update-PcagentKey {
    param(
        [Parameter(Mandatory = $true)][string]$NewExpiresDate  # yyyy-MM-dd
    )
    try {
        $parsed = [datetime]::ParseExact($NewExpiresDate, 'yyyy-MM-dd', $null)
    } catch {
        return [pscustomobject]@{ Ok = $false; Message = "日付が読めません: $NewExpiresDate（yyyy-MM-dd で指定してください）" }
    }
    if ($parsed.Date -le (Get-Date).Date) {
        return [pscustomobject]@{ Ok = $false; Message = "期限は未来の日付にしてください: $NewExpiresDate" }
    }

    $cfg = Get-PcagentConfig
    $pcagent = Get-ExePath 'pcagent.exe'
    $pcctl   = Get-ExePath 'pcctl.exe'
    if (-not (Test-Path -LiteralPath $pcagent) -or -not (Test-Path -LiteralPath $pcctl)) {
        return [pscustomobject]@{ Ok = $false; Message = 'pcagent.exe / pcctl.exe がスクリプトのフォルダに見つかりません' }
    }

    # 手順1: 古い鍵IDを読む
    $old = Read-KeyInfo
    $oldId = $old['CREDENTIAL_ID']

    $keyDir = $cfg['KEY_DIR']
    $tmpDir = Join-Path $keyDir '.new'
    if (-not (Test-Path -LiteralPath $tmpDir)) { [void](New-Item -ItemType Directory -Path $tmpDir -Force) }
    else {
        # 前回の残骸を消す
        Get-ChildItem -LiteralPath $tmpDir -Force -ErrorAction SilentlyContinue | Remove-Item -Force -Recurse -ErrorAction SilentlyContinue
    }

    try {
        # 手順2: gen-key を一時フォルダへ
        $r = Invoke-Captured -FilePath $pcctl -ArgumentList @('gen-key', '--out', $tmpDir)
        if ($r.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Message = "新しい鍵の生成に失敗しました: $($r.Error)$($r.Output)" }
        }
        $newId = ''
        if ($r.Output -match 'credential_id after registration:\s*([A-Za-z0-9]+)') { $newId = $Matches[1] }

        # 手順3: add-key で登録。返ってきた ID が gen-key のものと一致すること
        $r = Invoke-Captured -FilePath $pcagent -ArgumentList @(
            'admin', 'add-key',
            '--data-dir', $cfg['DATA_DIR'],
            '--pub-key',  (Join-Path $tmpDir 'client.pub'),
            '--token-file', (Join-Path $tmpDir 'token'),
            '--expires',  "$NewExpiresDate" + 'T00:00:00Z'
        )
        if ($r.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Message = "新しい鍵の登録に失敗しました: $($r.Error)$($r.Output)" }
        }
        if (-not $newId -and $r.Output -match 'credential_id[^:]*:\s*([A-Za-z0-9]+)') { $newId = $Matches[1] }
        $addId = ''
        if ($r.Output -match 'credential_id[^:]*:\s*([A-Za-z0-9]+)') { $addId = $Matches[1] }
        if (-not $newId) {
            return [pscustomobject]@{ Ok = $false; Message = '新しい credential_id を取得できませんでした。鍵は登録されていません' }
        }
        if ($addId -and ($addId -ne $newId)) {
            return [pscustomobject]@{ Ok = $false; Message = "add-key のID（$addId）と gen-key のID（$newId）が一致しません。古い鍵はそのままです" }
        }

        # 手順4: サーバーが起動中なら接続確認（本物の config はバックアップ→復旧）
        if (Get-PcagentProcessRunning) {
            $conn = Test-PcagentConnectionWithTmpKey -TmpDir $tmpDir -Config $cfg
            if (-not $conn.Ok) {
                return [pscustomobject]@{
                    Ok = $false
                    Message = "サーバーは起動していますが、新しい鍵での接続確認に失敗しました: $($conn.Message)。古い鍵はそのままです"
                }
            }
        }

        # 手順5: 新しい client.key / token を KEY_DIR へ。古いものは .old へ退避
        foreach ($name in @('client.key', 'token')) {
            $src = Join-Path $tmpDir $name
            if (-not (Test-Path -LiteralPath $src)) {
                return [pscustomobject]@{ Ok = $false; Message = "一時フォルダに $name がありません。古い鍵はそのままです" }
            }
        }
        foreach ($name in @('client.key', 'token')) {
            $dst = Join-Path $keyDir $name
            if (Test-Path -LiteralPath $dst) {
                Move-Item -LiteralPath $dst -Destination ($dst + '.old') -Force
            }
            Copy-Item -LiteralPath (Join-Path $tmpDir $name) -Destination $dst -Force
        }
        Write-KeyInfo -CredentialId $newId -Expires $NewExpiresDate

        # 一時フォルダを片付ける（中身は KEY_DIR にコピー済み）
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue

        # 手順6: 画面表示用の文言
        $driveMsg = @"
新しい鍵を Drive のフォルダ $($cfg['KEY_FOLDER']) にコピーしてください。
コピー先: $($cfg['KEY_FOLDER'])\client.key、token

「コピー完了・古い鍵を失効」ボタンで、古い鍵（$oldId）を失効できます。
"@
        return [pscustomobject]@{
            Ok               = $true
            NewCredentialId  = $newId
            OldCredentialId  = $oldId
            Expires          = $NewExpiresDate
            Message          = "新しい鍵を作成し、登録しました（ID: $newId、期限 $NewExpiresDate）"
            DriveCopyMessage = $driveMsg
        }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = "鍵の更新中にエラーが発生しました: $($_.Exception.Message)。古い鍵はそのままです" }
    }
}

# 一時的な config（key_id なし）と PCCTL_KEY_FILE / PCCTL_TOKEN_FILE で
# pcctl status を実行し、protocol: pcagent/1 が返るか確認する。
# 本物の config（%USERPROFILE%\.config\pcctl\config.json）はバックアップ→復旧。
function Test-PcagentConnectionWithTmpKey {
    param(
        [Parameter(Mandatory = $true)][string]$TmpDir,
        [Parameter(Mandatory = $true)][hashtable]$Config
    )
    $pcctl = Get-ExePath 'pcctl.exe'
    $realConfig = Join-Path $env:USERPROFILE '.config\pcctl\config.json'
    $backup = $null
    $hadRealConfig = Test-Path -LiteralPath $realConfig
    try {
        $cfgDir = Split-Path -Parent $realConfig
        if (-not (Test-Path -LiteralPath $cfgDir)) { [void](New-Item -ItemType Directory -Path $cfgDir -Force) }
        if ($hadRealConfig) {
            $backup = "$realConfig.bak-pcagent"
            Copy-Item -LiteralPath $realConfig -Destination $backup -Force
        }
        [System.IO.File]::WriteAllText($realConfig, '{"url": "http://127.0.0.1:18787"}', (New-Object System.Text.UTF8Encoding($false)))

        $env:PCCTL_KEY_FILE   = (Join-Path $TmpDir 'client.key')
        $env:PCCTL_TOKEN_FILE = (Join-Path $TmpDir 'token')

        $r = Invoke-Captured -FilePath $pcctl -ArgumentList @('status')
        if ($r.ExitCode -eq 0 -and $r.Output -match 'protocol:\s*pcagent/1') {
            return [pscustomobject]@{ Ok = $true; Message = '' }
        }
        return [pscustomobject]@{ Ok = $false; Message = "pcctl status が期待通りではありません（exit $($r.ExitCode)）: $($r.Error)$($r.Output)" }
    }
    finally {
        # 本物の config を必ず復旧する（元々無かった場合は一時 config を消す）
        try {
            if ($backup -and (Test-Path -LiteralPath $backup)) {
                Copy-Item -LiteralPath $backup -Destination $realConfig -Force
                Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
            }
            elseif (-not $hadRealConfig) {
                Remove-Item -LiteralPath $realConfig -Force -ErrorAction SilentlyContinue
            }
        } catch { }
        $env:PCCTL_KEY_FILE = $null
        $env:PCCTL_TOKEN_FILE = $null
    }
}

# ---------------------------------------------------------------- 失効確認
# KEY_FOLDER の client.key / token で pcctl status を実行し、
# 返ってきた key_id が新しい ID と一致するか確認する。
# 戻り値: [pscustomobject]@{ Verified(bool), KeyId, Message }
function Test-PcagentDriveKey {
    param(
        [Parameter(Mandatory = $true)][string]$ExpectedKeyId
    )
    $cfg = Get-PcagentConfig
    $keyFolder = $cfg['KEY_FOLDER']
    $pcctl = Get-ExePath 'pcctl.exe'
    $clientKey = Join-Path $keyFolder 'client.key'
    $tokenFile = Join-Path $keyFolder 'token'

    if (-not (Test-Path -LiteralPath $keyFolder)) {
        return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = "Drive の鍵フォルダが見つかりません: $keyFolder" }
    }
    if (-not (Test-Path -LiteralPath $clientKey) -or -not (Test-Path -LiteralPath $tokenFile)) {
        return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = "Drive の鍵フォルダに client.key / token がありません: $keyFolder" }
    }

    $realConfig = Join-Path $env:USERPROFILE '.config\pcctl\config.json'
    $backup = $null
    $hadRealConfig = Test-Path -LiteralPath $realConfig
    try {
        if ($hadRealConfig) {
            $backup = "$realConfig.bak-pcagent"
            Copy-Item -LiteralPath $realConfig -Destination $backup -Force
        }
        $cfgDir2 = Split-Path -Parent $realConfig
        if (-not (Test-Path -LiteralPath $cfgDir2)) { [void](New-Item -ItemType Directory -Path $cfgDir2 -Force) }
        [System.IO.File]::WriteAllText($realConfig, '{"url": "http://127.0.0.1:18787"}', (New-Object System.Text.UTF8Encoding($false)))
        $env:PCCTL_KEY_FILE = $clientKey
        $env:PCCTL_TOKEN_FILE = $tokenFile

        $r = Invoke-Captured -FilePath $pcctl -ArgumentList @('status')
        if ($r.ExitCode -ne 0 -or $r.Output -notmatch 'protocol:\s*pcagent/1') {
            return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = "接続確認に失敗しました: $($r.Error)$($r.Output)" }
        }
        $keyId = ''
        if ($r.Output -match 'key_id:\s*([A-Za-z0-9]+)') { $keyId = $Matches[1] }
        if (-not $keyId) {
            return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = 'status 出力から key_id を取れませんでした' }
        }
        if ($keyId -ne $ExpectedKeyId) {
            return [pscustomobject]@{ Verified = $false; KeyId = $keyId; Message = "Drive の鍵のID（$keyId）と新しいID（$ExpectedKeyId）が一致しません" }
        }
        return [pscustomobject]@{ Verified = $true; KeyId = $keyId; Message = 'Drive の鍵を確認できました' }
    }
    finally {
        try {
            if ($backup -and (Test-Path -LiteralPath $backup)) {
                Copy-Item -LiteralPath $backup -Destination $realConfig -Force
                Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
            }
            elseif (-not $hadRealConfig) {
                # 元々 config が無かった場合は一時 config を消す
                Remove-Item -LiteralPath $realConfig -Force -ErrorAction SilentlyContinue
            }
        } catch { }
        $env:PCCTL_KEY_FILE = $null
        $env:PCCTL_TOKEN_FILE = $null
    }
}

# ---------------------------------------------------------------- AI への引き継ぎ文言
function Get-HandoffText {
    $cfg = Get-PcagentConfig
    $info = Read-KeyInfo
    $url = Get-FunnelUrl
    if (-not $url) {
        $url = '（Tailscale のマシン名から自動で入ります。入らない場合は手で入力してください）'
    }

    $folderName = 'pcagent-keys'
    if ($cfg['KEY_FOLDER']) {
        $tail = Split-Path -Leaf $cfg['KEY_FOLDER']
        if ($tail) { $folderName = $tail }
    }

    $lines = @(
        '自宅PCに接続してください。',
        "URL: $url",
        "鍵ID: $($info['CREDENTIAL_ID'])（期限 $($info['EXPIRES'])）",
        "鍵とトークンは Google Drive の「$folderName」フォルダにあります。/tmp/pcctl にコピーして、pcctl で接続してください。"
    )
    return ($lines -join "`r`n")
}