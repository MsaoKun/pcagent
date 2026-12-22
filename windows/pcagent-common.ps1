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

# Compare folder spellings, not their on-disk identities. Do not treat
# empty or current-drive-relative paths as equivalent to any folder.
function Test-PcagentSameFolder {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    if ($Left -match '^(?:[A-Za-z]:(?![\\/])|[\\/](?![\\/]))' -or
        $Right -match '^(?:[A-Za-z]:(?![\\/])|[\\/](?![\\/]))') { return $false }
    try {
        $a = (Resolve-ScriptPath $Left).TrimEnd('\','/')
        $b = (Resolve-ScriptPath $Right).TrimEnd('\','/')
        return [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase)
    } catch { return $false }
}

# pcagent-settings.txt を 1 パス 1 行で読む。無ければ既定値でファイルを作る。
# 古い項目名（KEY_FOLDER / DATA_DIR / INSTALL_DIR / LISTEN）もそのまま読む。
function Get-PcagentConfig {
    $root = Get-ScriptRoot
    $defaults = [ordered]@{
        INSTALL_DIR = $root
        DATA_DIR    = (Join-Path $root 'data')
        KEY_DIR     = (Join-Path $root 'keys')
        VM_KEYS_DIR = (Join-Path $root 'vm-keys')
        KEY_FOLDER  = 'pcagent-keys'
        LISTEN      = $script:PcagentDefaultListen
        FUNNEL_URL  = ''
        MCP_ENABLED = 'false'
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
                'VM_KEYS_DIR' { $cfg['VM_KEYS_DIR'] = $val }
                'KEY_FOLDER'  { $cfg['KEY_FOLDER']  = $val }
                'LISTEN'      { $cfg['LISTEN']      = $val }
                'FUNNEL_URL'  { $cfg['FUNNEL_URL']  = $val }
                'MCP_ENABLED' { if ($val -ieq 'true') { $cfg['MCP_ENABLED'] = 'true' } else { $cfg['MCP_ENABLED'] = 'false' } }
            }
        }
        # 保存済みの相対パスはスクリプトのフォルダ基準で解決する
        $cfg['INSTALL_DIR'] = Resolve-ScriptPath $cfg['INSTALL_DIR']
        $cfg['DATA_DIR']    = Resolve-ScriptPath $cfg['DATA_DIR']
        $cfg['KEY_DIR']     = Resolve-ScriptPath $cfg['KEY_DIR']
        $cfg['VM_KEYS_DIR'] = Resolve-ScriptPath $cfg['VM_KEYS_DIR']
        $cfg['KEY_FOLDER']  = Resolve-ScriptPath $cfg['KEY_FOLDER']
    }
    else {
        Initialize-PcagentConfigFile
    }
    $cfg['KEY_FOLDER'] = Resolve-ScriptPath $cfg['KEY_FOLDER']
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
        @('VM_KEYS_DIR', (Join-Path $root 'vm-keys')),
        @('KEY_FOLDER', 'pcagent-keys'),
        @('LISTEN', $script:PcagentDefaultListen),
        @('FUNNEL_URL', ''),
        @('MCP_ENABLED', 'false')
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
    $order = @('INSTALL_DIR', 'DATA_DIR', 'KEY_DIR', 'VM_KEYS_DIR', 'KEY_FOLDER', 'LISTEN', 'FUNNEL_URL', 'MCP_ENABLED')
    $root = Get-ScriptRoot
    foreach ($k in $order) {
        if ($Config.ContainsKey($k)) {
            $v = [string]$Config[$k]
            # スクリプトのフォルダ配下のパスは相対形で書く（フォルダごと移動しても動くため）
            if ($k -in @('INSTALL_DIR', 'DATA_DIR', 'KEY_DIR', 'VM_KEYS_DIR') -and $v) {
                if ($v -eq $root) { $v = '.' }
                elseif ($v.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                    $v = $v.Substring($root.Length + 1)
                }
            }
            [void]$sb.AppendLine("$k=$v")
        }
    }
    $temp = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    $backup = $temp + '.bak'
    try {
        [IO.File]::WriteAllText($temp, $sb.ToString(), (New-Object System.Text.UTF8Encoding($true)))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp, $path, $backup) }
        else { [IO.File]::Move($temp, $path) }
    } finally {
        foreach ($file in @($temp,$backup)) {
            if ([IO.File]::Exists($file)) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        }
    }
}

# ---------------------------------------------------------------- 実行ヘルパー
# 隠しウィンドウで実行して Output を受け取る。ExitCode / Output / Error を返す。
# Quote Windows native arguments without using .NET Core ArgumentList.
function Join-NativeArguments {
    param([string[]]$ArgumentList)
    $quoted = foreach ($a in $ArgumentList) {
        if ($a.Length -eq 0 -or $a -match '[\s"]') {
            '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
        } else { $a }
    }
    return ($quoted -join ' ')
}

function Invoke-Captured {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$WorkingDirectory = $null,
        [int]$TimeoutMs = 15000,
        [hashtable]$EnvironmentOverrides = @{},
        [switch]$Utf8Output
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = Join-NativeArguments $ArgumentList
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    foreach ($name in $EnvironmentOverrides.Keys) {
        $psi.EnvironmentVariables[[string]$name] = [string]$EnvironmentOverrides[$name]
    }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($Utf8Output) {
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    }
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    try {
        [void]$p.Start()
        $stdout = $p.StandardOutput.ReadToEndAsync()
        $stderr = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch { }
            return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = 'command timed out' }
        }
        if (-not $stdout.Wait(1000) -or -not $stderr.Wait(1000)) {
            return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = 'output collection timed out' }
        }
        return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $stdout.Result; Error = $stderr.Result }
    } finally { $p.Dispose() }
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
    $info = [ordered]@{ CREDENTIAL_ID = ''; EXPIRES = ''; LINK_FOLDER = '' }
    if (-not (Test-Path -LiteralPath $path)) { return $info }
    $lines = @()
    try { $lines = @(Read-TextLines -Path $path) } catch { $lines = @() }
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ($t -match '^CREDENTIAL_ID\s*=\s*(.+)$') { $info['CREDENTIAL_ID'] = $Matches[1].Trim() }
        if ($t -match '^EXPIRES\s*=\s*(.+)$')       { $info['EXPIRES']       = $Matches[1].Trim() }
        if ($t -match '^LINK_FOLDER\s*=\s*(.+)$')   { $info['LINK_FOLDER']   = $Matches[1].Trim() }
    }
    return $info
}

function Write-KeyInfo {
    param(
        [Parameter(Mandatory = $true)][string]$CredentialId,
        [Parameter(Mandatory = $true)][string]$Expires,
        [hashtable]$Config = (Get-PcagentConfig)
    )
    $dir = $Config['KEY_DIR']
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $path = Join-Path $dir 'key-info.txt'
    $text = "CREDENTIAL_ID=$CredentialId`nEXPIRES=$Expires`nLINK_FOLDER=$($Config['KEY_FOLDER'])`n"
    $temp = Join-Path $dir ('.key-info-' + [guid]::NewGuid().ToString('N'))
    $backup = $temp + '.bak'
    try {
        [IO.File]::WriteAllText($temp, $text, (New-Object Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp, $path, $backup) }
        else { [IO.File]::Move($temp, $path) }
    } finally {
        if ([IO.File]::Exists($temp)) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
        if ([IO.File]::Exists($backup)) { Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue }
    }
}

# ---------------------------------------------------------------- サーバー状態
# Only the installed executable's serve instance is eligible for kill.
# An inaccessible matching process is unknown, not evidence that it stopped.
function Get-PcagentProcessState {
    $target = [System.IO.Path]::GetFullPath((Get-ExePath 'pcagent.exe'))
    $ids = @()
    $unknown = $false
    try {
        $all = @(Get-CimInstance Win32_Process -Filter "Name='pcagent.exe'" -OperationTimeoutSec 3 -ErrorAction Stop)
        foreach ($p in $all) {
            if (-not $p.ExecutablePath -or -not $p.CommandLine) { $unknown = $true; continue }
            if ($p.ExecutablePath -ieq $target -and $p.CommandLine -match '(?i)\s"?serve"?(?:\s|$)') {
                $ids += [int]$p.ProcessId
            }
        }
    } catch { $unknown = $true }
    return [pscustomobject]@{ Ids = @($ids); Unknown = $unknown }
}

function Get-PcagentProcessRunning {
    $p = Get-PcagentProcessState
    return ($p.Ids.Count -gt 0 -or $p.Unknown)
}

# Independent listening-port check (not merely HTTP failure).
function Get-PcagentPortState {
    param([string]$Listen)
    try {
        $uri = [uri]("http://$Listen/")
        $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        foreach ($ep in $listeners) {
            if ($ep.Port -eq $uri.Port) { return 'open' }
        }
        return 'closed'
    } catch { return 'unknown' }
}

function Test-PcagentHttpAlive {
    param([string]$Listen = '127.0.0.1:18787')
    $resp = $null
    try {
        $req = [System.Net.WebRequest]::Create("http://$Listen/v1/status")
        $req.Method = 'POST'
        $req.Proxy = $null
        $req.AllowAutoRedirect = $false
        $req.ContentType = 'application/json'
        $req.Timeout = 1500
        $req.ReadWriteTimeout = 1500
        $bytes = [System.Text.Encoding]::UTF8.GetBytes('{}')
        $req.ContentLength = $bytes.Length
        $stream = $req.GetRequestStream()
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Close() }
        try { $resp = $req.GetResponse() }
        catch [System.Net.WebException] { $resp = $_.Exception.Response }
        if (-not $resp -or [int]$resp.StatusCode -ne 401) { return $false }
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
        try {
            $buf = New-Object char[] 2048
            $n = $reader.ReadBlock($buf, 0, $buf.Length)
            $body = -join $buf[0..([Math]::Max(0, $n - 1))]
            return (($body | ConvertFrom-Json).code -eq 'missing_auth')
        } finally { $reader.Dispose() }
    } catch { return $false }
    finally { if ($resp) { $resp.Close() } }
}

function Test-PcagentLocalStatus {
    return (Test-PcagentHttpAlive -Listen (Get-PcagentConfig)['LISTEN'])
}

function Get-PcagentServerRunning {
    return ((Get-PcagentProcessRunning) -and (Test-PcagentLocalStatus))
}

# Parse the actual ServeConfig schema. Other applications on port 443 must
# not be overwritten or disabled. Empty config is a verified off state.
function Convert-FunnelState {
    param([string]$Json, [string]$Listen)
    try {
        $obj = ConvertFrom-Json -InputObject $Json -ErrorAction Stop
        if ($null -eq $obj) { return 'off' }
        if ($obj -isnot [pscustomobject]) { return 'unknown' }
        $expected = "http://$Listen".TrimEnd('/')
        $public = @()
        if ($obj.AllowFunnel) {
            $public = @($obj.AllowFunnel.PSObject.Properties | Where-Object { $_.Name -match ':443$' -and $_.Value -eq $true })
        }
        $web443 = @()
        if ($obj.Web) { $web443 = @($obj.Web.PSObject.Properties | Where-Object { $_.Name -match ':443$' }) }
        # 443 is reserved for pcagent only if its root proxy is the sole handler.
        foreach ($w in $web443) {
            $handlers = @($w.Value.Handlers.PSObject.Properties)
            if ($handlers.Count -ne 1 -or $handlers[0].Name -ne '/' -or ([string]$handlers[0].Value.Proxy).TrimEnd('/') -ne $expected) { return 'occupied' }
        }
        if ($obj.TCP -and $obj.TCP.PSObject.Properties['443'] -and $web443.Count -eq 0) { return 'occupied' }
        if ($public.Count -eq 0) { return 'off' }
        foreach ($p in $public) {
            if (-not ($web443 | Where-Object { $_.Name -eq $p.Name })) { return 'occupied' }
        }
        return 'on'
    } catch { return 'unknown' }
}

function Get-TailscaleFunnelState {
    param([switch]$RequireJson)
    $ts = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ts) { return 'unknown' }
    try {
        $listen = (Get-PcagentConfig)['LISTEN']
        $r = Invoke-Captured -FilePath $ts.Source -ArgumentList @('funnel','status','--json') -TimeoutMs 4000
        if ($r.ExitCode -eq 0) {
            $state = Convert-FunnelState -Json $r.Output -Listen $listen
            if ($state -ne 'unknown') { return $state }
        }
        if ($RequireJson) { return 'unknown' }
        # Compatibility fallback: no configuration, or an unambiguous single
        # public root route to this listener. Otherwise fail closed.
        $r = Invoke-Captured -FilePath $ts.Source -ArgumentList @('funnel','status') -TimeoutMs 4000
        if ($r.ExitCode -ne 0) { return 'unknown' }
        if ($r.Output -match '(?im)^\s*No serve config\s*$') { return 'off' }
        if ($r.Output -match '(?im)^\s*(?:is\s+|:\s*)?off\s*$') { return 'off' }
        $routes = @($r.Output -split '\r?\n' | Where-Object { $_ -match '(?i)\bproxy\b' })
        if ($r.Output -match '(?im)\bFunnel\s+on\b' -and $routes.Count -eq 1 -and $routes[0] -match ('(?i)http://' + [regex]::Escape($listen) + '/?\s*$')) { return 'on' }
        return 'unknown'
    } catch { return 'unknown' }
}

function Get-FunnelUrl {
    param([switch]$Actual)
    $cfg = Get-PcagentConfig
    if (-not $Actual -and $cfg['FUNNEL_URL']) { return $cfg['FUNNEL_URL'] }
    $ts = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ts) { return '' }
    try {
        $r = Invoke-Captured -FilePath $ts.Source -ArgumentList @('status','--json') -TimeoutMs 4000
        if ($r.ExitCode -ne 0) { return '' }
        $obj = $r.Output | ConvertFrom-Json
        $dns = ([string]$obj.Self.DNSName).TrimEnd('.')
        if ($dns) { return "https://$dns/" }
    } catch { }
    return ''
}


# ---------------------------------------------------------------- MCP (local administration only)
# The GUI manages Google/Gemini only. Its OAuth issuer must be the machine's
# actual Funnel HTTPS/443 origin, not a
# manually overridden handoff URL. Never use a path or silently change ports.
function Get-PcagentMcpOrigin {
    param([string]$Url = (Get-FunnelUrl -Actual))
    try {
        if (-not $Url) { return '' }
        $u = [uri]$Url
        if (-not $u.IsAbsoluteUri -or $u.Scheme -ne 'https' -or $u.Port -ne 443 -or
            $u.HostNameType -ne [UriHostNameType]::Dns -or -not $u.Host.EndsWith('.ts.net', [StringComparison]::OrdinalIgnoreCase) -or
            $u.UserInfo -or $u.Query -or $u.Fragment -or $u.AbsolutePath -ne '/') { return '' }
        return $u.GetLeftPart([UriPartial]::Authority)
    } catch { return '' }
}

# Detect the actual enabled runtime rather than inferring it from settings.
# Only the local listener is queried; no Funnel mutation or remote request.
function Get-PcagentMcpView {
    param([hashtable]$Config, $Runtime, [string]$Origin)
    $configured = $Config['MCP_ENABLED'] -eq 'true'
    $exists = Test-Path -LiteralPath (Join-Path $Config['DATA_DIR'] 'oauth.json') -PathType Leaf
    $state = 'unknown'
    if ($Runtime.Stopped) { $state = 'stopped' }
    elseif ($Runtime.Running) {
        $resp = $null
        try {
            $req = [Net.WebRequest]::Create("http://$($Config['LISTEN'])/.well-known/oauth-authorization-server")
            # Local health probe uses the expected public authority explicitly.
            # Never rely on X-Forwarded-Host or allow a loopback exception.
            if ($Origin) { $req.Host = ([uri]$Origin).Authority }
            $req.Method = 'GET'
            $req.Proxy = $null
            $req.AllowAutoRedirect = $false
            $req.Timeout = 1500
            $req.ReadWriteTimeout = 1500
            try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response }
            if ($resp -and [int]$resp.StatusCode -eq 404) { $state = 'off' }
            elseif ($resp -and [int]$resp.StatusCode -eq 200 -and $Origin) {
                $reader = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
                try {
                    $buf = New-Object char[] 8192
                    $n = $reader.ReadBlock($buf, 0, $buf.Length)
                    if ($n -gt 0 -and $n -lt $buf.Length) {
                        $doc = (-join $buf[0..($n-1)]) | ConvertFrom-Json
                        # A dedicated Devin listener has no dynamic registration endpoint.
                        if ($doc.issuer -ceq $Origin -and $doc.registration_endpoint -ceq "$Origin/oauth/register") { $state = 'on' }
                    }
                } finally { $reader.Dispose() }
            }
        } catch { } finally { if ($resp) { $resp.Close() } }
    }
    return [pscustomobject]@{ Configured=[bool]$configured; State=$state; Origin=$Origin; StoreExists=[bool]$exists }
}

function Set-PcagentMcpEnabled {
    param([bool]$Enabled)
    # No automatic restart or modification of the existing start/stop path.
    $runtime = Get-PcagentRuntimeState
    if (-not $runtime.Stopped) { throw 'サーバーを停止してから MCP 設定を変更してください' }
    if ($Enabled -and -not (Get-PcagentMcpOrigin)) { throw 'MCP 用の Funnel URL を取得できません' }
    $cfg = Get-PcagentConfig
    $cfg['MCP_ENABLED'] = if ($Enabled) { 'true' } else { 'false' }
    Set-PcagentConfigFile -Config $cfg
    return $cfg
}

function Test-PcagentMcpAdminId {
    param([string]$Action,[string]$Id)
    if ($Action -in @('approve','deny')) {
        if ($Id -cnotmatch '^req_[A-Za-z0-9_-]{43}$') { throw '認可リクエスト ID が不正です' }
    } elseif ($Action -eq 'revoke') {
        if ($Id -cnotmatch '^grant_[A-Za-z0-9_-]{43}$') { throw 'Grant ID が不正です' }
    } elseif ($Id) { throw '不要な ID が指定されました' }
}

function ConvertFrom-PcagentMcpAdminRows {
    param([string]$Output)
    $json = $Output.Trim()
    if (-not $json.StartsWith('[') -or -not $json.EndsWith(']')) { throw 'MCP 一覧の応答が不正です' }
    # Windows PowerShell 5.1 emits a top-level JSON array as one
    # pipeline object, even when it is empty. Parse it as an object
    # property and enumerate its rows explicitly, consistently in 5.1
    # and newer PowerShell. Validate all rows before emitting any.
    $parsed = ConvertFrom-Json -InputObject ('{"rows":' + $json + '}') -ErrorAction Stop
    if (@($parsed.PSObject.Properties).Count -ne 1 -or $parsed.rows -isnot [array]) { throw 'MCP 一覧の応答が不正です' }
    foreach ($row in $parsed.rows) {
        if ($null -eq $row -or $row -isnot [System.Management.Automation.PSCustomObject] -or $row -is [array]) { throw 'MCP 一覧の行が不正です' }
        $requestId = $row.request_id
        $grantId = $row.grant_id
        if ($requestId -is [string] -and $requestId -cmatch '^req_[A-Za-z0-9_-]{43}$' -and -not $row.PSObject.Properties['grant_id']) { continue }
        if ($grantId -is [string] -and $grantId -cmatch '^grant_[A-Za-z0-9_-]{43}$' -and -not $row.PSObject.Properties['request_id']) { continue }
        throw 'MCP 一覧の ID が不正です'
    }
    foreach ($row in $parsed.rows) { $row }
}

function Invoke-PcagentMcpAdmin {
    param([ValidateSet('open','close','list','approve','deny','revoke')][string]$Action,
          [string]$Id = '', [hashtable]$Config = (Get-PcagentConfig),
          [string]$Origin = (Get-PcagentMcpOrigin))
    if (-not $Origin -or (Get-PcagentMcpOrigin -Url $Origin) -cne $Origin) { throw 'MCP の公開 URL を確認できません' }
    Test-PcagentMcpAdminId -Action $Action -Id $Id
    $argsList = @('admin','mcp','--data-dir',$Config['DATA_DIR'],'--public-url',$Origin,$Action)
    if ($Id) { $argsList += $Id }
    $r = Invoke-Captured -FilePath (Get-ExePath 'pcagent.exe') -ArgumentList $argsList -TimeoutMs 2000 -Utf8Output
    if ($r.ExitCode -ne 0) { throw "MCP 管理処理を確認できません（exit $($r.ExitCode)）。状態・URL・アクセス権を確認し再試行してください" }
    if ($Action -eq 'list') {
        return ConvertFrom-PcagentMcpAdminRows $r.Output
    }
    return $r.Output.Trim()
}


# The Devin target comes from the explicit arguments of an existing process.
# Accept the unambiguous subset produced by pcagent's own Windows argument
# quoting. Quoting/unknown/duplicate target flags fail closed rather than
# guessing a listener or reading an OAuth database.
function ConvertFrom-PcagentDevinCommandLine {
    param([string]$CommandLine, [string]$Executable)
    if (-not $Executable -or [IO.Path]::GetFileName($Executable) -ine 'pcagent-devin-files.exe' -or
        -not $CommandLine -or $CommandLine.Length -gt 32767 -or $CommandLine -match '[\r\n]|\\+"') { return }
    $tokens = @()
    $index = 0
    $lex = [regex]'\G\s*(?:(?<key>--?[a-z-]+)=(?="))?(?:"(?<arg>[^"]*)"|(?<arg>[^\s"]+))(?=\s|$)'
    foreach ($m in $lex.Matches($CommandLine)) {
        if ($m.Index -ne $index) { return }
        $index += $m.Length
        $token = $m.Groups['arg'].Value
        if ($m.Groups['key'].Success) { $token = $m.Groups['key'].Value + '=' + $token }
        $tokens += $token
    }
    if ($CommandLine.Substring($index).Trim() -or $tokens.Count -lt 3 -or $tokens[1] -cne 'serve') { return }
    # Windows can supply argv[0] as just the expected basename. The actual
    # image path comes independently from CIM, and the socket owner PID must
    # still match. If a path is given in argv[0], require the same full path.
    if (-not [string]::Equals($tokens[0],'pcagent-devin-files.exe',[StringComparison]::OrdinalIgnoreCase)) {
        try {
            if ($tokens[0] -notmatch '^[a-z]:[\\/]' -or
                -not [string]::Equals([IO.Path]::GetFullPath($tokens[0]),[IO.Path]::GetFullPath($Executable),[StringComparison]::OrdinalIgnoreCase)) { return }
        } catch { return }
    }
    $opts = @{}
    for ($i = 2; $i -lt $tokens.Count; $i++) {
        if ($tokens[$i] -cnotmatch '^--?(?<name>[a-z-]+)(?:=(?<value>.*))?$') { return }
        $name = $Matches['name']
        $withValue = $tokens[$i].Contains('=')
        $value = $Matches['value']
        if ($name -eq 'mcp-devin-files') {
            if ($opts.ContainsKey($name) -or ($withValue -and $value -cne 'true')) { return }
            $opts[$name] = 'true'
            continue
        }
        if ($name -notin @('listen','data-dir','install-dir','mcp-public-url','mcp-protect-dir','timeout','max-jobs')) { return }
        if (-not $withValue) { $i++; if ($i -ge $tokens.Count) { return }; $value = $tokens[$i] }
        if (-not $value -or $value.StartsWith('-')) { return }
        if ($name -eq 'mcp-protect-dir') { continue }
        if ($opts.ContainsKey($name)) { return }
        $opts[$name] = $value
    }
    if (-not $opts['mcp-devin-files'] -or -not $opts['listen'] -or -not $opts['data-dir'] -or -not $opts['mcp-public-url']) { return }
    if ($opts['listen'] -cnotmatch '^(?<addr>127\.0\.0\.1|\[::1\]):(?<port>[1-9][0-9]{0,4})$' -or [int]$Matches['port'] -gt 65535) { return }
    $address = $Matches['addr'].Trim('[',']')
    $port = [int]$Matches['port']
    if ($opts['data-dir'] -notmatch '^[a-z]:[\\/]') { return }
    try {
        $u = [uri]$opts['mcp-public-url']
        if (-not $u.IsAbsoluteUri -or $u.Scheme -ne 'https' -or $u.HostNameType -ne [UriHostNameType]::Dns -or
            $u.UserInfo -or $u.Query -or $u.Fragment -or $u.AbsolutePath -ne '/') { return }
        $origin = $u.GetLeftPart([UriPartial]::Authority)
        if ($opts['mcp-public-url'].TrimEnd('/') -cne $origin) { return }
        return [pscustomobject]@{ Origin=$origin; Listen=$opts['listen']; Address=$address; Port=$port; DataDir=[IO.Path]::GetFullPath($opts['data-dir']) }
    } catch { return }
}

function Get-PcagentDevinLocalMetadata {
    param($Binding)
    $resp = $null
    try {
        $req = [Net.WebRequest]::Create("http://$($Binding.Listen)/.well-known/oauth-authorization-server")
        $req.Host = ([uri]$Binding.Origin).Authority
        $req.Method = 'GET'
        $req.Proxy = $null
        $req.AllowAutoRedirect = $false
        $req.Timeout = 1000
        $req.ReadWriteTimeout = 1000
        $resp = $req.GetResponse()
        if ([int]$resp.StatusCode -ne 200) { return }
        $reader = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        try {
            $buf = New-Object char[] 8192
            $n = $reader.ReadBlock($buf,0,$buf.Length)
            if ($n -gt 0 -and $n -lt $buf.Length) { return (-join $buf[0..($n-1)]) | ConvertFrom-Json -ErrorAction Stop }
        } finally { $reader.Dispose() }
    } catch { return }
    finally { if ($resp) { $resp.Close() } }
}

function Invoke-PcagentDevinStoreAdmin {
    param([ValidateSet('status','open','close','list','provision-devin-files','approve','deny','revoke')][string]$Action,
          [Parameter(Mandatory=$true)]$Target,[string]$Id = '')
    Test-PcagentMcpAdminId -Action $Action -Id $Id
    $argsList = @('admin','mcp','--data-dir',[string]$Target.DataDir,'--public-url',[string]$Target.Origin,'--require-mode','devin-files',$Action)
    if ($Id) { $argsList += $Id }
    # Execute only the installed standard admin, never a discovered executable.
    $r = Invoke-Captured -FilePath (Get-ExePath 'pcagent.exe') -ArgumentList $argsList -TimeoutMs 2000 -Utf8Output
    if ($r.ExitCode -ne 0) { throw 'Devin 用のローカル認証ストアを確認できません。バージョン・アクセス権・稼働状態を確認してください。' }
    if ($Action -eq 'list') { return ConvertFrom-PcagentMcpAdminRows $r.Output }
    return $r.Output.Trim()
}

function Get-PcagentDevinBinding {
    param([Parameter(Mandatory=$true)]$Process, [hashtable]$Config = (Get-PcagentConfig))
    if ($Process.Name -ine 'pcagent-devin-files.exe' -or -not $Process.CreationDate -or $Process.ProcessId -le 0) { return }
    $binding = ConvertFrom-PcagentDevinCommandLine -CommandLine $Process.CommandLine -Executable $Process.ExecutablePath
    if (-not $binding -or (Test-PcagentSameFolder $binding.DataDir $Config['DATA_DIR']) -or $binding.Listen -ceq $Config['LISTEN']) { return }
    if (([uri]$binding.Origin).Port -eq 443) {
        $google = Get-PcagentMcpOrigin
        if (-not $google -or $binding.Origin -ceq $google) { return }
    }
    $socket = @(Get-NetTCPConnection -LocalAddress $binding.Address -LocalPort $binding.Port -State Listen -ErrorAction SilentlyContinue)
    if ($socket.Count -ne 1 -or $socket[0].OwningProcess -ne $Process.ProcessId) { return }
    $meta = Get-PcagentDevinLocalMetadata $binding
    if (-not $meta -or $meta.issuer -cne $binding.Origin -or
        $meta.authorization_endpoint -cne "$($binding.Origin)/oauth/authorize" -or
        $meta.token_endpoint -cne "$($binding.Origin)/oauth/token" -or
        $meta.PSObject.Properties['registration_endpoint'] -or
        @($meta.token_endpoint_auth_methods_supported).Count -ne 1 -or $meta.token_endpoint_auth_methods_supported[0] -cne 'none') { return }
    $binding | Add-Member -NotePropertyName ProcessId -NotePropertyValue ([int]$Process.ProcessId)
    $binding | Add-Member -NotePropertyName Created -NotePropertyValue $Process.CreationDate
    return $binding
}

function Test-PcagentSameDevinBinding {
    param($First,$Second)
    return ($First -and $Second -and $First.ProcessId -eq $Second.ProcessId -and
        $First.Created -eq $Second.Created -and $First.Origin -ceq $Second.Origin -and
        $First.Listen -ceq $Second.Listen -and (Test-PcagentSameFolder $First.DataDir $Second.DataDir))
}

function Confirm-PcagentDevinTarget {
    param([Parameter(Mandatory=$true)]$Target)
    $process = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$Target.ProcessId)" -Property Name,ProcessId,ExecutablePath,CommandLine,CreationDate -ErrorAction Stop
    $actual = if ($process) { Get-PcagentDevinBinding -Process $process } else { $null }
    if (-not (Test-PcagentSameDevinBinding $Target $actual)) { throw 'Devin の管理対象が変わったか確認できません。管理画面を開き直してください。' }
    $status = Invoke-PcagentDevinStoreAdmin -Action 'status' -Target $actual | ConvertFrom-Json -ErrorAction Stop
    if ($status.mode -cne 'devin-files' -or $status.origin -cne $actual.Origin -or $status.accepting -isnot [bool] -or
        $status.enrollment -cnotin @('accepting','closed','full') -or $status.accepting -ne ($status.enrollment -ceq 'accepting') -or
        $status.client_id -isnot [string] -or ($status.client_id -and $status.client_id -cnotmatch '^cli_[A-Za-z0-9_-]{43}$')) {
        throw 'Devin 専用ストアと接続先を照合できません。'
    }
    return $status
}

function Get-PcagentDevinTargets {
    param([switch]$SingleCandidate)
    $options = @{}
    # History shares the normal start/stop/status worker; bound its WMI wait.
    if ($SingleCandidate) { $options['OperationTimeoutSec'] = 2 }
    $processes = @(Get-CimInstance Win32_Process -Filter "Name = 'pcagent-devin-files.exe'" -Property Name,ProcessId,ExecutablePath,CommandLine,CreationDate @options -ErrorAction Stop)
    # The compact history must never guess, or probe a series of ambiguous
    # candidates on every refresh. The management picker keeps its full list.
    if ($SingleCandidate -and $processes.Count -ne 1) { return }
    if ($processes.Count -gt 16) { throw 'Devin の稼働候補が多すぎます。' }
    $cfg = Get-PcagentConfig
    foreach ($process in $processes) {
        $item = Get-PcagentDevinBinding -Process $process -Config $cfg
        if ($item) { $item }
    }
}

function Get-PcagentDevinSetupFields {
    param([Parameter(Mandatory=$true)]$Target,[string]$ClientId)
    if ($ClientId -and $ClientId -cnotmatch '^cli_[A-Za-z0-9_-]{43}$') { throw 'Devin 用のクライアント ID を確認できません。' }
    # Public, selectable fields for Devin's standalone MCP editor. This is
    # not a plugin manifest and never supplies a secret or auth header.
    return [pscustomobject]@{ ServerUrl="$($Target.Origin)/mcp"; ClientId=$ClientId;
        Scopes='mcp:read mcp:write'; Callback='https://api.devin.ai/mcp/oauth/callback' }
}




function Get-PcagentRuntimeState {
    $cfg = Get-PcagentConfig
    $p = Get-PcagentProcessState
    $port = Get-PcagentPortState -Listen $cfg['LISTEN']
    $alive = $port -eq 'open' -and (Test-PcagentHttpAlive -Listen $cfg['LISTEN'])
    $stopped = -not $p.Unknown -and $p.Ids.Count -eq 0 -and $port -eq 'closed'
    $running = $alive -and $p.Ids.Count -gt 0
    return [pscustomobject]@{
        ProcessIds = @($p.Ids); ProcessUnknown = $p.Unknown
        Port = $port; Alive = $alive; Stopped = $stopped; Running = $running
    }
}

# Read the identity from the local installation, never from the public URL.
# This is an identifier, not a credential. Do not create or repair it here.
function Get-PcagentServerId {
    param([hashtable]$Config = (Get-PcagentConfig))
    try {
        if (-not $Config['DATA_DIR']) { return '' }
        $path = Join-Path $Config['DATA_DIR'] 'server-id.txt'
        $item = Get-Item -LiteralPath $path -ErrorAction Stop
        if ($item.PSIsContainer -or $item.Length -ne 33 -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return '' }
        $id = [IO.File]::ReadAllText($path)
        if ($id -cmatch '\A[0-9a-f]{32}\n\z') { return $id.Substring(0,32) }
    } catch { }
    return ''
}

function Get-PcagentSnapshot {
    $state = Get-PcagentRuntimeState
    $connections = if ($state.Stopped) { 'サーバー停止中（接続なし）' }
        else { Get-PcagentConnections }
    $cfg = Get-PcagentConfig
    $url = Get-FunnelUrl
    $actual = if ($cfg['FUNNEL_URL']) { Get-FunnelUrl -Actual } else { $url }
    $origin = Get-PcagentMcpOrigin -Url $actual
    return [pscustomobject]@{
        Runtime = $state; Funnel = (Get-TailscaleFunnelState)
        Url = $url; Connections = @($connections)
        DevinConnections = @(Get-PcagentDevinHistory -Config $cfg)
        ServerId = (Get-PcagentServerId -Config $cfg)
        Mcp = (Get-PcagentMcpView -Config $cfg -Runtime $state -Origin $origin)
    }
}

function Wait-PcagentRuntime {
    param([bool]$WantRunning, [int]$Seconds = 20)
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        $state = Get-PcagentRuntimeState
        if (($WantRunning -and $state.Running) -or (-not $WantRunning -and $state.Stopped)) { return $state }
        Start-Sleep -Milliseconds 300
    } while ([DateTime]::UtcNow -lt $deadline)
    return $state
}

# --bg can survive reboot without a local backend. The GUI exposes this as
# a distinct action: never delegate to full Stop or terminate any process.
function Disable-PcagentStaleFunnel {
    $ts = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $ts -or (Get-TailscaleFunnelState -RequireJson) -ne 'on' -or -not (Get-PcagentRuntimeState).Stopped) {
        return [pscustomobject]@{ Ok=$false; Message='pcagent 専用の Funnel とサーバー停止を再確認できません。変更しません' }
    }
    $off = Invoke-Captured -FilePath $ts.Source -ArgumentList @('funnel','--https=443','off')
    if ($off.ExitCode -ne 0 -or (Get-TailscaleFunnelState -RequireJson) -ne 'off' -or -not (Get-PcagentRuntimeState).Stopped) {
        return [pscustomobject]@{ Ok=$false; Message='Funnel の公開解除とサーバー停止を確認できません' }
    }
    return [pscustomobject]@{ Ok=$true; Message='残存していた Funnel の公開解除を確認しました' }
}

# Explicit GUI Start (not the status poll or merely opening the GUI).
function Start-PcagentGuiServer {
    $info = Read-KeyInfo
    if (-not $info['CREDENTIAL_ID']) { return [pscustomobject]@{ Ok=$false; Message='先に鍵をリンクまたは初期設定してください' } }
    $cfg = Get-PcagentConfig
    $probe = Get-PcagentFolderLink -Config $cfg
    if ($probe.Ok -and $probe.State -eq 'registered' -and $probe.KeyId -eq $info['CREDENTIAL_ID']) {
        $local = Start-PcagentServer -KeepFunnelOff -RecoverStaleFunnel
        if (-not $local.Ok) { return $local }
        if (-not (Test-PcagentKeyConnection -KeyDirectory $cfg['KEY_FOLDER'] -Config $cfg -ExpectedKeyId $probe.KeyId).Verified) {
            return [pscustomobject]@{ Ok=$false; Message='起動後の鍵認証に失敗しました。Funnel は公開しません' }
        }
    }
    return (Start-PcagentServer)
}

function Start-PcagentServer {
    param([switch]$KeepFunnelOff, [switch]$RecoverStaleFunnel)
    $cfg = Get-PcagentConfig
    $pcagent = Get-ExePath 'pcagent.exe'
    $state = Get-PcagentRuntimeState
    $funnel = Get-TailscaleFunnelState
    if ($RecoverStaleFunnel -and $KeepFunnelOff -and $state.Stopped -and $funnel -eq 'on') {
        $cleared = Disable-PcagentStaleFunnel
        if (-not $cleared.Ok) { return $cleared }
        $funnel = 'off'
    }
    if ($funnel -in @('unknown','occupied') -or ($KeepFunnelOff -and $funnel -ne 'off')) { return [pscustomobject]@{ Ok = $false; Message = 'Funnel 443 の状態が不明、または期待した状態ではありません' } }
    $wasRunning = $state.Running
    if (-not $state.Running) {
        if (-not $state.Stopped) { return [pscustomobject]@{ Ok = $false; Message = '既存プロセス・ポートの状態を確認してください' } }
        if (-not (Test-Path -LiteralPath $pcagent)) { return [pscustomobject]@{ Ok = $false; Message = 'pcagent.exe が見つかりません' } }
        $serveArgs = @('serve','--data-dir',$cfg['DATA_DIR'],'--listen',$cfg['LISTEN'],'--install-dir',$cfg['INSTALL_DIR'],'--timeout','300','--max-jobs','4')
        if ($cfg['MCP_ENABLED'] -eq 'true') {
            $origin = Get-PcagentMcpOrigin
            if (-not $origin) { return [pscustomobject]@{ Ok=$false; Message='MCP 用の Funnel URL を取得できません。Tailscale を確認してください' } }
            $serveArgs += @('--mcp-public-url', $origin)
        }
        try { Start-Process -FilePath $pcagent -ArgumentList (Join-NativeArguments $serveArgs) -WorkingDirectory (Get-ScriptRoot) -WindowStyle Hidden }
        catch { return [pscustomobject]@{ Ok = $false; Message = 'pcagent.exe を起動できませんでした' } }
        $state = Wait-PcagentRuntime -WantRunning $true
        if (-not $state.Running) { return [pscustomobject]@{ Ok = $false; Message = '起動確認に失敗（プロセスまたは HTTP 応答なし）' } }
    }
    if ($cfg['MCP_ENABLED'] -eq 'true') {
        $view = Get-PcagentMcpView -Config $cfg -Runtime $state -Origin (Get-PcagentMcpOrigin)
        if ($view.State -ne 'on') { return [pscustomobject]@{ Ok=$false; Message='MCP の起動・公開 URL が確認できません。Funnel の公開設定は変更しません' } }
    } elseif ($wasRunning -and $funnel -eq 'off' -and -not $KeepFunnelOff) {
        # Never publish an existing MCP-enabled server as disabled.
        $view = Get-PcagentMcpView -Config $cfg -Runtime $state -Origin ''
        if ($view.State -ne 'off') { return [pscustomobject]@{ Ok=$false; Message='MCP 無効設定と稼働状態が一致しません。サーバーを停止してから起動してください' } }
    }
    if ($KeepFunnelOff) { return [pscustomobject]@{ Ok = ((Get-TailscaleFunnelState) -eq 'off'); Message = 'ローカル起動・Funnel オフを確認' } }
    if ($funnel -ne 'on') {
        $ts = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $ts) { return [pscustomobject]@{ Ok = $false; Message = 'サーバー起動済み、tailscale.exe がありません' } }
        $r = Invoke-Captured -FilePath $ts.Source -ArgumentList @('funnel','--https=443','--bg',$cfg['LISTEN'])
        if ($r.ExitCode -ne 0 -or (Get-TailscaleFunnelState) -ne 'on') {
            return [pscustomobject]@{ Ok = $false; Message = "サーバー起動済み、Funnel 公開確認失敗（終了コード $($r.ExitCode)）" }
        }
    }
    return [pscustomobject]@{ Ok = $true; Message = 'サーバー起動・Funnel 公開設定を確認しました' }
}

function Stop-PcagentServer {
    $msgs = @()
    $ok = $true
    $commands = @()
    # Cut off the public entry first; attempt local shutdown even if this fails.
    $fs = Get-TailscaleFunnelState
    if ($fs -eq 'on') {
        $ts = Get-Command tailscale.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        try {
            if (-not $ts) { throw 'tailscale unavailable' }
            $r = Invoke-Captured -FilePath $ts.Source -ArgumentList @('funnel','--https=443','off')
            $commands += [pscustomobject]@{ Command = 'funnel off'; ExitCode = $r.ExitCode }
            if ($r.ExitCode -ne 0) { $ok = $false; $msgs += "Funnel 停止コマンド失敗（終了コード $($r.ExitCode)）" }
        } catch { $commands += [pscustomobject]@{ Command = 'funnel off'; ExitCode = $null }; $ok = $false; $msgs += 'Funnel 停止コマンドを実行できませんでした' }
    } elseif ($fs -in @('unknown','occupied')) {
        $ok = $false
        $msgs += 'Funnel 443 の状態不明または他用途のため変更しません'
    }
    $p = Get-PcagentProcessState
    foreach ($id in $p.Ids) {
        try {
            $r = Invoke-Captured -FilePath "$env:SystemRoot\System32\taskkill.exe" -ArgumentList @('/PID',[string]$id,'/T','/F')
            $commands += [pscustomobject]@{ Command = "taskkill PID $id"; ExitCode = $r.ExitCode }
            if ($r.ExitCode -ne 0) { $ok = $false; $msgs += "taskkill PID $id 失敗（終了コード $($r.ExitCode)）" }
        } catch { $commands += [pscustomobject]@{ Command = "taskkill PID $id"; ExitCode = $null }; $ok = $false; $msgs += "PID $id の停止要求失敗" }
    }
    $state = Wait-PcagentRuntime -WantRunning $false
    $fs = Get-TailscaleFunnelState
    if (-not $state.Stopped) {
        $ok = $false
        $msgs += "停止未確認：プロセス=$($state.ProcessIds -join ',')、不明=$($state.ProcessUnknown)、ポート=$($state.Port)"
    } else { $msgs += 'サーバーの停止・待受ポート閉鎖を確認しました' }
    if ($fs -eq 'off') { $msgs += 'Funnel 公開解除設定を確認しました' }
    else { $ok = $false; $msgs += "Funnel 停止未確認（$fs）" }
    return [pscustomobject]@{
        Ok = $ok; Message = ($msgs -join ' / '); Stopped = [bool]$state.Stopped
        Port = $state.Port; Funnel = $fs; ProcessIds = @($state.ProcessIds)
        ProcessUnknown = [bool]$state.ProcessUnknown; Commands = @($commands)
    }
}

# Keep the GUI runspace as the asynchronous coordinator, but execute stop
# in a fresh Windows PowerShell process with the GUI's existing OS token.
# No elevation, extra service, remote command, or on-disk result is needed.
function Invoke-PcagentStopProcess {
    param(
        [Parameter(Mandatory = $true)][string]$CommonPath,
        [ValidateRange(1, 300000)][int]$TimeoutMs = 120000
    )
    try {
        $common = [IO.Path]::GetFullPath($CommonPath)
        if (-not [IO.File]::Exists($common)) { throw 'common script missing' }
        # A literal quoted path in an encoded script avoids shell interpolation,
        # including paths with spaces, Japanese characters, and apostrophes.
        $literal = "'" + $common.Replace("'", "''") + "'"
        $command = '$ErrorActionPreference = ''Stop''; $common = ' + $literal + [Environment]::NewLine + @'
try {
    . $common
    $result = Stop-PcagentServer
    if ($null -eq $result -or $result.Ok -isnot [bool]) { throw 'Invalid stop result' }
    $payload = [pscustomobject]@{
        Result = $result
        WorkerPid = $PID
        WorkerSession = [Diagnostics.Process]::GetCurrentProcess().SessionId
    }
    $json = ConvertTo-Json -InputObject $payload -Depth 6 -Compress
    # Base64 transports UTF-8 Japanese text through Windows PowerShell 5.1's
    # console encoding without relying on the parent's console code page.
    [Console]::WriteLine('PCAGENT_STOP_V1:' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)))
    if ($result.Ok) { exit 0 }
    exit 1
} catch {
    # Do not echo arbitrary exception text or captured process output.
    [Console]::Error.WriteLine('pcagent stop worker: ' + $_.Exception.GetType().Name)
    exit 2
}
'@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $r = Invoke-Captured -FilePath $exe -ArgumentList @('-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-EncodedCommand',$encoded) -WorkingDirectory (Split-Path -Parent $common) -TimeoutMs $TimeoutMs
    } catch {
        return [pscustomobject]@{ Ok = $false; Message = '独立 PowerShell の起動に失敗しました'; ExitCode = $null; Port = 'unknown'; Funnel = 'unknown' }
    }

    if ($r.ExitCode -eq -1) {
        # The existing bounded capture helper kills the child on timeout.
        # The stop may already have partially executed; never infer success.
        $message = if ($r.Error -eq 'command timed out') { '独立 PowerShell がタイムアウトしました（停止結果不明）' }
            else { '独立 PowerShell の出力取得に失敗しました（停止結果不明）' }
        return [pscustomobject]@{ Ok = $false; Message = $message; ExitCode = -1; Port = 'unknown'; Funnel = 'unknown' }
    }

    try {
        $records = @($r.Output -split '\r?\n' | Where-Object { $_ -match '^PCAGENT_STOP_V1:[A-Za-z0-9+/=]+$' })
        if ($records.Count -ne 1 -or $r.ExitCode -notin @(0,1)) { throw 'Missing stop result' }
        $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($records[0].Substring('PCAGENT_STOP_V1:'.Length)))
        $data = ConvertFrom-Json -InputObject $json -ErrorAction Stop
        $result = $data.Result
        if ($result.Ok -isnot [bool] -or $result.Stopped -isnot [bool] -or
            $result.ProcessUnknown -isnot [bool] -or
            $result.Port -notin @('open','closed','unknown') -or
            $result.Funnel -notin @('on','off','unknown','occupied') -or
            $result.Ok -ne ($r.ExitCode -eq 0) -or
            ($result.Ok -and (-not $result.Stopped -or $result.ProcessUnknown -or
                @($result.ProcessIds).Count -ne 0 -or $result.Port -ne 'closed' -or $result.Funnel -ne 'off'))) {
            throw 'Inconsistent stop result'
        }
        $result | Add-Member -NotePropertyName ExitCode -NotePropertyValue $r.ExitCode
        $result | Add-Member -NotePropertyName WorkerPid -NotePropertyValue $data.WorkerPid
        $result | Add-Member -NotePropertyName WorkerSession -NotePropertyValue $data.WorkerSession
        # Show the child exit code and each native command's exit code, even on
        # success; the GUI also performs its own subsequent snapshot.
        $codes = @()
        foreach ($entry in @($result.Commands)) {
            if ($null -ne $entry) {
                $code = if ($null -eq $entry.ExitCode) { '不明' } else { [string]$entry.ExitCode }
                $codes += "$($entry.Command)=$code"
            }
        }
        $detail = "独立 PowerShell exit=$($r.ExitCode); PID=$($data.WorkerPid); Session=$($data.WorkerSession); Port=$($result.Port); Funnel=$($result.Funnel)"
        if ($codes.Count) { $detail += '; ' + ($codes -join ', ') }
        $result.Message = "$($result.Message) / $detail"
        return $result
    } catch {
        return [pscustomobject]@{
            Ok = $false; Message = "独立 PowerShell の停止結果を取得できませんでした（exit $($r.ExitCode)）"
            ExitCode = $r.ExitCode; Port = 'unknown'; Funnel = 'unknown'
        }
    }
}

# ---------------------------------------------------------------- 最近の接続（監査ログ）
# Only authenticated HTTP requests within the last five minutes. An IP is
# an observed address, not a device/session identity. The audit log is read
# only; rejected requests and async job completion records remain on disk.
function Get-PcagentConnections {
    param([DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $cfg = Get-PcagentConfig
    $path = Join-Path $cfg['DATA_DIR'] 'audit.jsonl'
    $empty = '直近5分の認証済み接続はありません'
    if (-not (Test-Path -LiteralPath $path)) { return @($empty) }

    $cutoff = $Now.AddMinutes(-5)
    $stats = @{}
    $stream = $null
    $reader = $null
    try {
        # Go writes UTF-8 JSONL. Permit concurrent append and log rotation.
        $sharing = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $sharing)
        $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8, $true)
        while ($null -ne ($line = $reader.ReadLine())) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $obj = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            if ($obj -isnot [pscustomobject]) { continue }

            # REST authentication and real MCP operation admission only.
            # Exclude discovery, enrollment, rejects and async completion.
            $restAccepted = $obj.PSObject.Properties['result'] -and $obj.result -ceq '' -and
                $obj.key_id -and $obj.method -in @('GET','POST')
            $mcpAccepted = $obj.method -ceq 'MCP' -and $obj.result -ceq 'accepted' -and
                $obj.grant_id -and $obj.client_id -and $obj.path -in @('pc_status','pc_ls','pc_read','pc_write','pc_delete','pc_exec','pc_jobs','pc_job','pc_cancel')
            if (-not ($restAccepted -or $mcpAccepted)) { continue }

            $stamp = [DateTimeOffset]::MinValue
            if (-not [DateTimeOffset]::TryParse([string]$obj.time,
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$stamp)) { continue }
            if ($stamp -lt $cutoff -or $stamp -gt $Now) { continue }

            $ip = [string]$obj.client_ip
            if (-not $obj.PSObject.Properties['client_ip'] -and $obj.remote_addr) {
                $ra = [string]$obj.remote_addr
                if ($ra -match '^\[(.+)\]:\d+$') { $ip = $Matches[1] }
                elseif ($ra -match '^([^:]+):\d+$') { $ip = $Matches[1] }
                else { $ip = $ra }
            }
            if (-not $ip) { continue }
            $address = $null
            if (-not [Net.IPAddress]::TryParse($ip, [ref]$address)) { continue }
            if ($address.IsIPv4MappedToIPv6) { $address = $address.MapToIPv4() }
            $ip = $address.ToString()
            if (-not $stats.ContainsKey($ip) -or $stamp -gt $stats[$ip].Last) {
                $stats[$ip] = [pscustomobject]@{ IP = $ip; Last = $stamp }
            }
        }
    } catch {
        return @('監査ログを読めませんでした')
    } finally {
        if ($reader) { $reader.Dispose() }
        if ($stream) { $stream.Dispose() }
    }

    if ($stats.Count -eq 0) { return @($empty) }
    $sorted = @($stats.Values | Sort-Object -Property @{Expression={$_.Last};Descending=$true}, @{Expression={$_.IP};Descending=$false} | Select-Object -First 5)
    foreach ($rec in $sorted) {
        '{0}  {1}' -f $rec.Last.ToLocalTime().ToString('HH:mm:ss'), $rec.IP
    }
}

# This is a recent activity view, not a list of current sessions or grants.
# Events come from the verified dedicated listener's own log, never the
# standard listener, an arbitrary config entry, or the OAuth database.
function Get-PcagentDevinHistory {
    param([hashtable]$Config = (Get-PcagentConfig), [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    try {
        try { $targets = @(Get-PcagentDevinTargets -SingleCandidate) }
        catch { return '専用接続先を確認できません' }
        if ($targets.Count -ne 1 -or -not $targets[0].DataDir -or -not $Config['DATA_DIR'] -or
            (Test-PcagentSameFolder $targets[0].DataDir $Config['DATA_DIR'])) {
            return '専用接続先を確認できません'
        }
        $dir = [IO.DirectoryInfo]::new($targets[0].DataDir)
        # Do not follow a junction or symlink to a different log/store.
        for ($ancestor = $dir; $null -ne $ancestor; $ancestor = $ancestor.Parent) {
            if (-not $ancestor.Exists -or ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                return '専用監査ログを読めませんでした'
            }
        }
        $path = Join-Path $dir.FullName 'audit.jsonl'
        try { $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
        catch [Management.Automation.ItemNotFoundException] { return '直近5分の記録はありません' }
        if ($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return '専用監査ログを読めませんでした'
        }

        # Read a bounded suffix; never scan a long-lived file from the start
        # on the five-second status worker and don't parse partial writes.
        $sharing = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        $stream = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, $sharing)
        try {
            $length = $stream.Length
            $want = [int][Math]::Min($length, 262144L)
            $offset = $length - $want
            [void]$stream.Seek($offset,[IO.SeekOrigin]::Begin)
            $bytes = New-Object byte[] $want
            $read = 0
            while ($read -lt $want) {
                $n = $stream.Read($bytes,$read,$want - $read)
                if ($n -eq 0) { break }
                $read += $n
            }
        } finally { $stream.Dispose() }
        $text = [Text.Encoding]::UTF8.GetString($bytes,0,$read)
        $lines = $text -split "\n"
        $cutoff = $Now.AddMinutes(-5)
        $stats = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $labels = @{ pc_ls='ファイル一覧成功'; pc_read='ファイル読込成功'; pc_write='ファイル書込成功' }
        for ($i = [int]($offset -gt 0); $i -lt $lines.Count - 1; $i++) {
            $line = $lines[$i]
            if ($line.Length -eq 0 -or $line.Length -gt 4096) { continue }
            try { $row = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            if ($row -isnot [pscustomobject] -or $row -is [array] -or
                $row.method -isnot [string] -or $row.path -isnot [string] -or $row.result -isnot [string] -or
                $row.client_id -isnot [string] -or $row.client_id -cnotmatch '\Acli_[A-Za-z0-9_-]{43}\z' -or
                $row.grant_id -isnot [string] -or $row.grant_id -cnotmatch '\Agrant_[A-Za-z0-9_-]{43}\z' -or
                $row.time -isnot [string] -or $row.time -cnotmatch '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?(?:Z|[+-]\d\d:\d\d)\z') { continue }
            # Go's RFC3339Nano may exceed the 7 fractional digits native
            # to Windows .NET ticks. Keep the same instant to tick precision.
            $stampText = $row.time -creplace '(\.\d{7})\d+(?=Z|[+-]\d\d:\d\d\z)','$1'
            $when = [DateTimeOffset]::MinValue
            if (-not [DateTimeOffset]::TryParse($stampText, [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::None, [ref]$when) -or $when -lt $cutoff -or $when -gt $Now) { continue }

            # The OAuth transport rows include "event" and path=event;
            # operation-handler rows omit it, and "ok" (not "accepted")
            # means the file handler returned success.
            $kind = ''; $detail = ''
            $transport = $row.event -is [string] -and $row.event -ceq $row.path
            if ($transport -and $row.method -ceq 'OAUTH' -and $row.path -ceq 'token' -and $row.result -ceq 'code_exchanged' -and
                $row.request_id -is [string] -and $row.request_id -cmatch '\Areq_[A-Za-z0-9_-]{43}\z') {
                $kind = 'auth'; $detail = 'OAuth 認証成立'
            } elseif ($row.method -ceq 'MCP' -and $row.result -ceq 'ok') {
                if ($transport -and $row.path -cin @('mcp_initialize','mcp_initialized','mcp_tools_list','mcp_tools_call')) {
                    $kind = 'mcp'
                    $detail = switch -CaseSensitive ($row.path) {
                        'mcp_tools_list' { 'MCP ツール一覧' }
                        'mcp_tools_call' { 'MCP 接続確認' }
                        default { 'MCP 初期化' }
                    }
                } elseif (-not $row.PSObject.Properties['event'] -and $row.path -cin @('pc_ls','pc_read','pc_write')) {
                    $kind = 'file'; $detail = $labels[$row.path]
                }
            }
            if (-not $kind) { continue }
            $key = "$($row.grant_id):$kind"
            if (-not $stats.ContainsKey($key) -or $when -ge $stats[$key].Last) {
                $stats[$key] = [pscustomobject]@{ Last = $when; Order = $i; Label = $detail }
            }
        }
        if ($stats.Count -eq 0) {
            if ($offset -gt 0 -or $read -lt $want) { return '読み取った範囲に記録はありません（ログの一部）' }
            return '直近5分の記録はありません'
        }
        $recent = $stats.Values | Sort-Object -Property @{Expression={$_.Last};Descending=$true}, @{Expression={$_.Order};Descending=$true} | Select-Object -First 5
        foreach ($item in $recent) { '{0}  {1}' -f $item.Last.ToLocalTime().ToString('HH:mm:ss'), $item.Label }
    } catch {
        return '専用監査ログを読めませんでした'
    }
}

# ---------------------------------------------------------------- 初期化
function Get-PcagentIsFirstRun {
    $cfg = Get-PcagentConfig
    return (-not (Test-Path -LiteralPath (Join-Path $cfg['DATA_DIR'] 'credentials.json')) -and -not (Test-Path -LiteralPath (Get-KeyInfoPath)))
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

    try { Assert-PcagentVmLayout -Config $Config } catch { return [pscustomobject]@{ Ok = $false; Message = 'VM_KEYS_DIR の設定または既存の鍵フォルダを確認してください' } }

    # 1) admin init
    if (-not (Test-Path -LiteralPath $Config['DATA_DIR'])) {
        [void](New-Item -ItemType Directory -Path $Config['DATA_DIR'] -Force)
    }
    $r = Invoke-Captured -FilePath $pcagent -ArgumentList @('admin', 'init', '--data-dir', $Config['DATA_DIR'])
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Message = "admin init に失敗しました: $($r.Error)$($r.Output)" }
    }

    # 2) gen-key
    try { $keyDir = New-PcagentKeyStage -Config $Config } catch { return [pscustomobject]@{ Ok = $false; Message = '鍵の一時フォルダを作成できません。keys\.new / .old を確認してください' } }
    $r = Invoke-Captured -FilePath $pcctl -ArgumentList @('gen-key', '--out', $keyDir, '--expires', "${Expires}T00:00:00Z")
    if ($r.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Message = "gen-key に失敗しました（exit $($r.ExitCode)）" }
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
        return [pscustomobject]@{ Ok = $false; Message = "add-key に失敗しました（exit $($r.ExitCode)）" }
    }
    if (-not $credId -and $r.Output -match 'credential_id[^:]*:\s*([A-Za-z0-9]+)') {
        $credId = $Matches[1]
    }
    if (-not $credId) {
        return [pscustomobject]@{ Ok = $false; Message = 'credential_id を出力から取得できませんでした' }
    }

    # 4) Publish all three files, then write management metadata.
    try { Publish-PcagentVmKeys -Config $Config -Stage $keyDir -CredentialId $credId -Expires $Expires }
    catch { return [pscustomobject]@{ Ok = $false; Message = 'VM 用鍵の配置に失敗しました。keys\.new とサーバーの鍵登録状態を確認してください' } }

    # 5) 案内メッセージ
    $keyFolder = $Config['KEY_FOLDER']
    $msg = @"
初期設定が完了しました（鍵ID: $credId、期限 $Expires）。

次の手順:
1. $($Config['VM_KEYS_DIR']) の中身3点（client.key、client.pub、token）だけを実際に使用する Google Drive の鍵フォルダへコピーしてください。
2. GUI の設定でそのフォルダを選択し、「保存・リンク」を実行してください（現在の設定先: $keyFolder）。
3. 鍵フォルダと登録の一致確認後に「AIに渡す情報をコピー」が利用できます。
"@
    return [pscustomobject]@{ Ok = $true; Message = $msg }
}

# VM handoff is a dedicated directory containing exactly the three files.
# Keep it inside the protected installation directory, away from data,
# management keys and the Drive destination. Never follow junctions.
function Test-PcagentPathWithin {
    param([string]$Path, [string]$Parent)
    $p = [IO.Path]::GetFullPath($Path).TrimEnd('\','/')
    $q = [IO.Path]::GetFullPath($Parent).TrimEnd('\','/')
    return ($p -ieq $q -or $p.StartsWith($q + '\', [StringComparison]::OrdinalIgnoreCase))
}

function Assert-PcagentVmLayout {
    param([hashtable]$Config)
    $vm = $Config['VM_KEYS_DIR']
    if (-not $vm -or -not (Test-PcagentPathWithin $vm $Config['INSTALL_DIR']) -or
        (Test-PcagentPathWithin $Config['INSTALL_DIR'] $vm)) {
        throw 'VM_KEYS_DIR must be a dedicated subdirectory of INSTALL_DIR.'
    }
    foreach ($name in @('KEY_DIR','DATA_DIR','KEY_FOLDER')) {
        if ($Config[$name] -and ((Test-PcagentPathWithin $vm $Config[$name]) -or
            (Test-PcagentPathWithin $Config[$name] $vm))) {
            throw 'VM_KEYS_DIR must not overlap management, data or Drive directories.'
        }
    }
    foreach ($dir in @($vm,$Config['KEY_DIR'])) {
        $p = [IO.Path]::GetFullPath($dir)
        while ($p) {
            if (Test-Path -LiteralPath $p) {
                $item = Get-Item -LiteralPath $p -Force
                if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                    throw 'Key directory or ancestor is not a normal directory.'
                }
            }
            $p = [IO.Path]::GetDirectoryName($p)
        }
    }
    if (Test-Path -LiteralPath $vm) {
        $items = @(Get-ChildItem -LiteralPath $vm -Force)
        if ($items.Count -ne 0 -and $items.Count -ne 3) { throw 'VM_KEYS_DIR contains an incomplete or unexpected bundle.' }
        foreach ($item in $items) {
            if ($item.PSIsContainer -or $item.Name -cnotin @('client.key','client.pub','token') -or
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'VM_KEYS_DIR contains an unexpected entry.'
            }
        }
    }
    if (Test-Path -LiteralPath (Join-Path $Config['KEY_DIR'] '.old')) {
        throw 'Previous key backup remains in KEY_DIR\.old; finish or inspect the previous rotation first.'
    }
}

function New-PcagentKeyStage {
    param([hashtable]$Config)
    Assert-PcagentVmLayout -Config $Config
    if (Test-Path -LiteralPath (Join-Path $Config['KEY_DIR'] 'rotation-pending.json')) { throw 'Finish the previous rotation first.' }
    $stage = Join-Path $Config['KEY_DIR'] '.new'
    if (Test-Path -LiteralPath $stage) { throw 'KEY_DIR\.new remains from a previous attempt; inspect it before retrying.' }
    [void](New-Item -ItemType Directory -Path $stage -Force)
    return $stage
}

function Publish-PcagentVmKeys {
    param([hashtable]$Config, [string]$Stage, [string]$CredentialId, [string]$Expires)
    Assert-PcagentVmLayout -Config $Config
    $names = @('client.key','client.pub','token')
    foreach ($name in $names) {
        $file = Get-Item -LiteralPath (Join-Path $Stage $name) -Force
        if ($file.PSIsContainer -or $file.Length -eq 0 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Generated key bundle is incomplete.'
        }
    }
    $vm = [IO.Path]::GetFullPath($Config['VM_KEYS_DIR']).TrimEnd('\','/')
    $parent = Split-Path -Parent $vm
    $next = Join-Path $parent ('.vm-keys-next-' + [guid]::NewGuid().ToString('N'))
    $previous = Join-Path $parent ('.vm-keys-previous-' + [guid]::NewGuid().ToString('N'))
    $backup = Join-Path $Config['KEY_DIR'] '.old'
    $backedUp = $false
    $movedOld = $false
    $published = $false
    $committed = $false
    try {
        [void](New-Item -ItemType Directory -Path $next -Force)
        foreach ($name in $names) {
            Copy-Item -LiteralPath (Join-Path $Stage $name) -Destination (Join-Path $next $name) -ErrorAction Stop
        }
        if (Test-Path -LiteralPath $vm) {
            if (@(Get-ChildItem -LiteralPath $vm -Force).Count -gt 0) {
                [void](New-Item -ItemType Directory -Path $backup -ErrorAction Stop)
                $backedUp = $true
                foreach ($name in $names) {
                    Copy-Item -LiteralPath (Join-Path $vm $name) -Destination (Join-Path $backup $name) -ErrorAction Stop
                }
            }
            [IO.Directory]::Move($vm, $previous)
            $movedOld = $true
        }
        # Same-parent rename publishes a complete bundle, not three individual
        # overwrites. key-info changes only after the new bundle is present.
        [IO.Directory]::Move($next, $vm)
        $published = $true
        Write-KeyInfo -CredentialId $CredentialId -Expires $Expires -Config $Config
        $committed = $true
    } finally {
        if (-not $committed) {
            if ($published) { [IO.Directory]::Move($vm, $next) }
            if ($movedOld) { [IO.Directory]::Move($previous, $vm) }
            if ($backedUp) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction SilentlyContinue }
        }
        if (Test-Path -LiteralPath $next) { Remove-Item -LiteralPath $next -Recurse -Force -ErrorAction SilentlyContinue }
        if ($committed -and $movedOld) { Remove-Item -LiteralPath $previous -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($committed) { Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue }
}

function Clear-PcagentVmKeyBackup {
    param([hashtable]$Config)
    $backup = Join-Path $Config['KEY_DIR'] '.old'
    if (-not (Test-Path -LiteralPath $backup)) { return }
    $item = Get-Item -LiteralPath $backup -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Invalid key backup directory.'
    }
    foreach ($name in @('client.key','client.pub','token')) {
        $path = Join-Path $backup $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
    }
    if (@(Get-ChildItem -LiteralPath $backup -Force).Count -eq 0) { Remove-Item -LiteralPath $backup -Force -ErrorAction Stop }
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

    if (-not $oldId) { return [pscustomobject]@{ Ok = $false; Message = '現在の鍵 ID が見つかりません' } }

    try {
        $tmpDir = New-PcagentKeyStage -Config $cfg
        # 手順2: gen-key を一時フォルダへ
        $r = Invoke-Captured -FilePath $pcctl -ArgumentList @('gen-key', '--out', $tmpDir, '--expires', "${NewExpiresDate}T00:00:00Z")
        if ($r.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Message = "新しい鍵の生成に失敗しました（exit $($r.ExitCode)）" }
        }
        $newId = ''
        if ($r.Output -match 'credential_id after registration:\s*([A-Za-z0-9]+)') { $newId = $Matches[1] }

        # 手順3: add-key で登録。返ってきた ID が gen-key のものと一致すること
        $r = Invoke-Captured -FilePath $pcagent -ArgumentList @(
            'admin', 'add-key',
            '--data-dir', $cfg['DATA_DIR'],
            '--pub-key',  (Join-Path $tmpDir 'client.pub'),
            '--token-file', (Join-Path $tmpDir 'token'),
            '--expires',  "${NewExpiresDate}T00:00:00Z"
        )
        if ($r.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Message = "新しい鍵の登録に失敗しました（exit $($r.ExitCode)）" }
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

        # 手順4: サーバーが起動中なら独立した子プロセスで接続確認
        if (Get-PcagentProcessRunning) {
            $conn = Test-PcagentConnectionWithTmpKey -TmpDir $tmpDir -Config $cfg -ExpectedKeyId $newId
            if (-not $conn.Ok) {
                return [pscustomobject]@{
                    Ok = $false
                    Message = "サーバーは起動していますが、新しい鍵での接続確認に失敗しました: $($conn.Message)。古い鍵はそのままです"
                }
            }
        }

        # 手順5: 検証済みの3点を VM_KEYS_DIR へ公開。管理情報は KEY_DIR。
        $pending = @{ OldId=$oldId; NewId=$newId; Config=$cfg; Expires=$NewExpiresDate } | ConvertTo-Json -Depth 5 -Compress
        [IO.File]::WriteAllText((Join-Path $cfg['KEY_DIR'] 'rotation-pending.json'), $pending, (New-Object Text.UTF8Encoding($false)))
        Publish-PcagentVmKeys -Config $cfg -Stage $tmpDir -CredentialId $newId -Expires $NewExpiresDate

        # 手順6: 画面表示用の文言
        $driveMsg = @"
コピー元: $($cfg['VM_KEYS_DIR'])
このフォルダの中身3点（client.key、client.pub、token）だけを Drive のフォルダ $($cfg['KEY_FOLDER']) にコピーしてください。
keys フォルダや key-info.txt はコピー不要です。

「コピー完了・古い鍵を失効」ボタンで、古い鍵（$oldId）を失効できます。
"@
        return [pscustomobject]@{
            Ok               = $true
            NewCredentialId  = $newId
            OldCredentialId  = $oldId
            Expires          = $NewExpiresDate
            RotationConfig   = $cfg.Clone()
            Message          = "新しい鍵を作成し、登録しました（ID: $newId、期限 $NewExpiresDate）"
            DriveCopyMessage = $driveMsg
        }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = "鍵の更新中にエラーが発生しました: $($_.Exception.Message)。古い鍵はそのままです" }
    }
}

# pcctl derives its config path from os.UserHomeDir (USERPROFILE on Windows).
# Only its child process sees this isolated profile and credential paths.
# The actual user's config and environment are never edited, even on failure.
function Test-PcagentKeyConnection {
    param(
        [Parameter(Mandatory = $true)][string]$KeyDirectory,
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][string]$ExpectedKeyId
    )
    $profileDir = $null
    try {
        # Do not transmit credentials to an external URL from a settings file.
        $listen = [string]$Config['LISTEN']
        if ($listen -notmatch '^(?:127\.0\.0\.1|localhost|\[::1\]):[0-9]{1,5}$') {
            return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = 'LISTEN はループバックアドレスとポートを指定してください' }
        }
        $uri = [uri]("http://$listen/")
        if (-not $uri.IsLoopback -or $uri.Port -lt 1) {
            return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = 'LISTEN が無効です' }
        }

        $profileDir = Join-Path ([System.IO.Path]::GetTempPath()) ('pcagent-check-' + [guid]::NewGuid().ToString('N'))
        $configDir = Join-Path $profileDir '.config\pcctl'
        [void](New-Item -ItemType Directory -Path $configDir -Force -ErrorAction Stop)
        $serverId = Get-PcagentServerId -Config $Config
        if (-not $serverId) { return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = 'ローカル Server ID を確認できません' } }
        $json = @{ url = "http://$listen"; key_id = $ExpectedKeyId; server_id = $serverId } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText((Join-Path $configDir 'config.json'), $json, (New-Object System.Text.UTF8Encoding($false)))

        $childEnv = @{
            USERPROFILE = $profileDir
            PCCTL_KEY_FILE = (Join-Path $KeyDirectory 'client.key')
            PCCTL_TOKEN_FILE = (Join-Path $KeyDirectory 'token')
            NO_PROXY = 'localhost,127.0.0.1,::1'
        }
        $r = Invoke-Captured -FilePath (Get-ExePath 'pcctl.exe') -ArgumentList @('status') -EnvironmentOverrides $childEnv
        # Never include raw process output in a verification error.
        if ($r.ExitCode -ne 0 -or $r.Output -notmatch '(?m)^protocol:\s*pcagent/2[ \t\r]*$') {
            return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = "pcctl status による接続確認に失敗しました（exit $($r.ExitCode)）" }
        }
        if ($r.Output -notmatch ('(?m)^server_id:[ \t]*' + [regex]::Escape($serverId) + '[ \t\r]*$')) {
            return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = '接続先 Server ID が一致しません' }
        }
        $id = ''
        if ($r.Output -match '(?m)^key_id:[ \t]*([A-Za-z0-9]+)[ \t\r]*$') { $id = $Matches[1] }
        if (-not $id -or $id -cne $ExpectedKeyId) {
            return [pscustomobject]@{ Verified = $false; KeyId = $id; Message = '接続確認で期待した鍵 ID と一致しません' }
        }
        return [pscustomobject]@{ Verified = $true; KeyId = $id; Message = '鍵の接続を確認できました' }
    } catch {
        return [pscustomobject]@{ Verified = $false; KeyId = ''; Message = '鍵の接続確認を実行できませんでした' }
    } finally {
        if ($profileDir) { Remove-Item -LiteralPath $profileDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Test-PcagentConnectionWithTmpKey {
    param(
        [Parameter(Mandatory = $true)][string]$TmpDir,
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][string]$ExpectedKeyId
    )
    $r = Test-PcagentKeyConnection -KeyDirectory $TmpDir -Config $Config -ExpectedKeyId $ExpectedKeyId
    return [pscustomobject]@{ Ok = $r.Verified; Message = $r.Message }
}

# Local administrative inspection never sends secrets to the network.
function Get-PcagentFolderLink {
    param([hashtable]$Config, [switch]$Register, [string]$Expires, [string]$PreviousId, [string]$ExpectedId, [switch]$AllowLegacy)
    try {
        $folder = Resolve-ScriptPath $Config['KEY_FOLDER']
        if (-not $folder -or $folder -match '[#"\r\n]') { throw 'invalid folder' }
        foreach ($name in @('KEY_DIR','DATA_DIR','VM_KEYS_DIR')) {
            if ($Config[$name] -and ((Test-PcagentPathWithin $folder $Config[$name]) -or
                (Test-PcagentPathWithin $Config[$name] $folder))) { throw 'overlap' }
        }
        $key = Join-Path $folder 'client.key'
        $token = Join-Path $folder 'token'
        if (-not (Test-Path -LiteralPath $key -PathType Leaf) -or -not (Test-Path -LiteralPath $token -PathType Leaf)) {
            return [pscustomobject]@{ Ok=$false; Missing=$true; Message='鍵フォルダに client.key と token が必要です。現在の登録を維持します' }
        }
        $args = @('admin','link-key','--data-dir',$Config['DATA_DIR'],'--key-file',$key,'--token-file',$token)
        if ($Register) {
            $args += @('--expires',$Expires,'--expected-id',$ExpectedId)
            if ($PreviousId) { $args += @('--replace-id',$PreviousId) }
            if ($AllowLegacy) { $args += '--allow-legacy' }
        } else { $args += '--check' }
        $r = Invoke-Captured -FilePath (Get-ExePath 'pcagent.exe') -ArgumentList $args
        if ($r.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok=$false; Missing=$false; Message='鍵の確認・登録に失敗しました（同期中、形式不正、失効・期限切れ、登録競合の可能性）。現在の状態を確認してください' }
        }
        $x = ConvertFrom-Json -InputObject $r.Output -ErrorAction Stop
        if ($x.credential_id -notmatch '^[a-f0-9]{16}$' -or $x.state -notin @('new','legacy','registered','switched') -or
            ($Register -and $x.state -notin @('registered','switched'))) { throw 'invalid result' }
        $date = ''
        if ($x.expires_at) { $date = ([DateTimeOffset]::Parse($x.expires_at)).UtcDateTime.ToString('yyyy-MM-dd') }
        return [pscustomobject]@{ Ok=$true; Missing=$false; State=$x.state; KeyId=$x.credential_id; Expires=$date; Message='鍵フォルダを確認しました' }
    } catch { return [pscustomobject]@{ Ok=$false; Missing=$false; Message='鍵フォルダを確認できませんでした' } }
}

function Test-PcagentRotationPending {
    param([hashtable]$Config)
    foreach ($name in @('.new','.old','rotation-pending.json')) {
        if (Test-Path -LiteralPath (Join-Path $Config['KEY_DIR'] $name)) { return $true }
    }
    return $false
}

function Get-PcagentPendingRotation {
    $cfg = Get-PcagentConfig
    $path = Join-Path $cfg['KEY_DIR'] 'rotation-pending.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $x = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path)) -ErrorAction Stop
        $snapshot = @{}
        foreach ($property in $x.Config.PSObject.Properties) { $snapshot[$property.Name] = [string]$property.Value }
        if ($x.OldId -notmatch '^[a-f0-9]{16}$' -or $x.NewId -notmatch '^[a-f0-9]{16}$' -or
            $x.OldId -eq $x.NewId -or $x.NewId -ne (Read-KeyInfo)['CREDENTIAL_ID'] -or
            -not (Test-PcagentRotationTarget -Config $cfg -RotationConfig $snapshot)) { return $null }
        return [pscustomobject]@{ OldId=$x.OldId; NewId=$x.NewId; Expires=$x.Expires; RotationConfig=$snapshot }
    } catch { return $null }
}

function Get-PcagentLinkStatus {
    $cfg = Get-PcagentConfig
    if (Test-PcagentRotationPending -Config $cfg) { return [pscustomobject]@{ State='pending'; Message='ローカルの鍵更新が未完了です。コピー・旧鍵失効を先に完了してください' } }
    $probe = Get-PcagentFolderLink -Config $cfg
    if (-not $probe.Ok) {
        if ($probe.Missing) {
            $message = "鍵フォルダ未配置または同期未完了: $($cfg['KEY_FOLDER']) に client.key と token が必要です。現在の登録は変更しません。"
            $message += [Environment]::NewLine + "初回生成した現在の鍵一式が $($cfg['VM_KEYS_DIR']) にある場合は、その3点を実際の Drive 鍵フォルダへコピーしてください。既存の鍵がある場合はそのフォルダを使用してください。"
            $message += [Environment]::NewLine + '設定の「参照」で実在する鍵フォルダを選び、「保存・リンク」を実行してください。同期完了・登録一致後に接続情報をコピーできます。'
            return [pscustomobject]@{ State='warning'; Missing=$true; Message=$message }
        }
        return [pscustomobject]@{ State='warning'; Missing=$false; Message=$probe.Message }
    }
    $old = Read-KeyInfo
    if ($probe.State -eq 'registered' -and $probe.KeyId -ceq $old['CREDENTIAL_ID'] -and
        $probe.Expires -eq $old['EXPIRES'] -and
        (Test-PcagentSameFolder $old['LINK_FOLDER'] $cfg['KEY_FOLDER'])) {
        return [pscustomobject]@{ State='matched'; Message='鍵フォルダ・登録一致' }
    }
    if ($probe.State -eq 'legacy') {
        return [pscustomobject]@{ State='legacy'; Message='未登録の旧形式の鍵です。ペアを自動検証できないため、保存・リンクで明示的に取り込んでください' }
    }
    return [pscustomobject]@{ State='changed'; Message='鍵フォルダの変更を検出しました'; Folder=$cfg['KEY_FOLDER']; KeyId=$probe.KeyId; Expires=$probe.Expires }
}

function Invoke-PcagentFolderRelink {
    param([string]$Folder, [string]$ExpiresDate, [string]$CommonPath, [switch]$AllowLegacy, [string]$ExpectedId)
    $phase = '事前確認'
    $switched = $false
    try {
        $cfg = Get-PcagentConfig
        $next = $cfg.Clone()
        $next['KEY_FOLDER'] = Resolve-ScriptPath $Folder
        if ($ExpectedId -and -not (Test-PcagentSameFolder $Folder $cfg['KEY_FOLDER'])) { throw 'configured folder changed' }
        if (Test-PcagentRotationPending -Config $cfg) { throw 'rotation pending' }
        $probe = Get-PcagentFolderLink -Config $next
        if (-not $probe.Ok) { return $probe }
        if ($ExpectedId -and $ExpectedId -cne $probe.KeyId) { throw 'candidate changed' }
        if ($probe.State -eq 'legacy' -and -not $AllowLegacy) {
            return [pscustomobject]@{ Ok=$false; Message='未登録の旧形式の鍵は自動取り込みできません。同期完了を確認し、明示的に保存・リンクしてください' }
        }
        $old = Read-KeyInfo
        if ((Test-PcagentSameFolder $cfg['KEY_FOLDER'] $next['KEY_FOLDER']) -and $probe.State -eq 'registered' -and
            $probe.KeyId -ceq $old['CREDENTIAL_ID'] -and $probe.Expires -eq $old['EXPIRES'] -and
            (-not $old['LINK_FOLDER'] -or (Test-PcagentSameFolder $old['LINK_FOLDER'] $next['KEY_FOLDER']))) {
            # Adopt metadata for a legacy existing link without restarting.
            if (-not $old['LINK_FOLDER']) { Write-KeyInfo -CredentialId $probe.KeyId -Expires $probe.Expires -Config $next }
            return [pscustomobject]@{ Ok=$true; Message='現在の鍵は登録済みです（期限変更・再起動なし）' }
        }
        $state = Get-PcagentRuntimeState
        if (-not $state.Running -and -not $state.Stopped) { throw 'runtime unknown' }
        $funnel = Get-TailscaleFunnelState
        if ($funnel -notin @('on','off') -or ($state.Stopped -and $funnel -eq 'on')) { throw 'publication unknown' }
        $phase = '旧鍵失効・新鍵登録'
        $expiry = ([datetime]::ParseExact($ExpiresDate,'yyyy-MM-dd',$null)).ToString('yyyy-MM-dd') + 'T00:00:00Z'
        if (Test-PcagentRotationPending -Config $cfg) { throw 'rotation pending' }
        $linked = Get-PcagentFolderLink -Config $next -Register -Expires $expiry -PreviousId $old['CREDENTIAL_ID'] -ExpectedId $probe.KeyId -AllowLegacy:$AllowLegacy
        if (-not $linked.Ok) { return $linked }
        $switched = $true
        # Revocation is permanent. Never roll back to the old credential.
        $phase = '設定保存'
        Write-KeyInfo -CredentialId $linked.KeyId -Expires $linked.Expires -Config $next
        Set-PcagentConfigFile -Config $next
        if ($state.Running) {
            $phase = '停止'
            if (-not (Invoke-PcagentStopProcess -CommonPath $CommonPath).Ok) { throw 'stop failed' }
            $phase = 'ローカル再起動'
            if (-not (Start-PcagentServer -KeepFunnelOff).Ok) { throw 'start failed' }
            $phase = '認証確認'
            if (-not (Test-PcagentKeyConnection -KeyDirectory $next['KEY_FOLDER'] -Config $next -ExpectedKeyId $linked.KeyId).Verified) { throw 'verify failed' }
            if ($funnel -eq 'on') {
                $phase = 'Funnel 復旧'
                if (-not (Start-PcagentServer).Ok) { throw 'publication failed' }
            }
        }
        $mode = if ($state.Running) { '再起動・認証確認済み' } else { '停止状態を維持。次回起動時に認証確認します' }
        return [pscustomobject]@{ Ok=$true; Message="鍵リンク完了（ID: $($linked.KeyId)、期限 $($linked.Expires)）。旧リンクの鍵は切替時に失効。$mode" }
    } catch {
        $message = if ($switched) { '鍵の切替は実行済みです。旧鍵を再有効化せず、ローカルで設定・起動状態を確認してください' } else { '鍵の切替前に失敗しました。現在の登録を確認してください' }
        return [pscustomobject]@{ Ok=$false; Message="鍵リンクの$phase に失敗しました。$message" }
    }
}

# ---------------------------------------------------------------- 失効確認
function Test-PcagentDriveKey {
    param(
        [Parameter(Mandatory = $true)][string]$ExpectedKeyId,
        [Parameter(Mandatory = $true)][hashtable]$Config
    )
    $keyFolder = $Config['KEY_FOLDER']
    if (-not (Test-Path -LiteralPath $keyFolder) -or
        -not (Test-Path -LiteralPath (Join-Path $keyFolder 'client.key') -PathType Leaf) -or
        -not (Test-Path -LiteralPath (Join-Path $keyFolder 'token') -PathType Leaf)) {
        return [pscustomobject]@{ Verified = $false; Missing = $true; KeyId = ''; Message = 'Drive の鍵フォルダまたは鍵ファイルが見つかりません' }
    }
    $r = Test-PcagentKeyConnection -KeyDirectory $keyFolder -Config $Config -ExpectedKeyId $ExpectedKeyId
    return [pscustomobject]@{ Verified = $r.Verified; Missing = $false; KeyId = $r.KeyId; Message = $r.Message }
}

# Revoke against the store used for registration, never an implicit default.
function Test-PcagentRotationTarget {
    param([hashtable]$Config, [hashtable]$RotationConfig)
    if (-not $Config -or -not $RotationConfig) { return $false }
    foreach ($name in @('DATA_DIR','KEY_DIR','VM_KEYS_DIR','LISTEN')) {
        if (-not $Config[$name] -or $Config[$name] -ne $RotationConfig[$name]) { return $false }
    }
    return (Test-PcagentSameFolder $Config['KEY_FOLDER'] $RotationConfig['KEY_FOLDER'])
}

function Revoke-PcagentOldKey {
    param(
        [Parameter(Mandatory = $true)][string]$OldKeyId,
        [Parameter(Mandatory = $true)][string]$NewKeyId,
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][hashtable]$RotationConfig
    )
    if ($OldKeyId -eq $NewKeyId -or -not (Test-PcagentRotationTarget -Config $Config -RotationConfig $RotationConfig)) {
        return [pscustomobject]@{ Ok = $false; Message = '失効対象の鍵 ID または登録時の設定が一致しません' }
    }
    $r = Invoke-Captured -FilePath (Get-ExePath 'pcagent.exe') -ArgumentList @('admin', 'revoke', '--data-dir', $Config['DATA_DIR'], $OldKeyId)
    $message = "旧鍵の失効処理（exit $($r.ExitCode)）"
    if ($r.ExitCode -eq 0) {
        try {
            Clear-PcagentVmKeyBackup -Config $Config
            $pending = Join-Path $Config['KEY_DIR'] 'rotation-pending.json'
            if (Test-Path -LiteralPath $pending) { Remove-Item -LiteralPath $pending -Force -ErrorAction Stop }
        }
        catch { $message += ' / 退避ファイルの削除に失敗しました（KEY_DIR\.old を確認）' }
    }
    return [pscustomobject]@{ Ok = ($r.ExitCode -eq 0); Message = $message }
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

    $serverId = Get-PcagentServerId -Config $cfg
    if (-not $serverId) { throw 'Server ID が未生成または不正です。先にサーバーを起動して確認してください' }
    $lines = @(
        '自宅PCに接続してください。',
        "Server ID: $serverId",
        "pcctl の config.json にこの PC の完全な server_id を設定してください。公開 URL の応答から自動取得・変更しないでください。",
        "URL: $url",
        "鍵ID: $($info['CREDENTIAL_ID'])（期限 $($info['EXPIRES'])）",
        "接続に必要な client.key と token は Google Drive の「$folderName」フォルダにあります。PC で鍵を更新した場合は vm-keys（VM_KEYS_DIR）の中身3点（client.key、client.pub、token）だけを Drive へコピーします。VM では Drive から /tmp/pcctl にコピーして、pcctl で接続してください。"
    )
    return ($lines -join "`r`n")
}