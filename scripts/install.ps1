# 轻芽 Qingya (v2) 安装与本机管理（Windows PowerShell，单二进制 qingya.exe）
# 交互：irm https://raw.githubusercontent.com/ynlea/agent-status/main/scripts/install.ps1 | iex
# 非交互：
#   .\install.ps1 install -Role monitor -ServerUrl http://127.0.0.1:29125 -Key KEY -Yes
#   .\install.ps1 install -Role monitor -ServerUrl http://127.0.0.1:29125 -PairToken TOKEN -FromServer -Yes
#   .\install.ps1 update  -Role all -Version v2.0.0 -Yes
#   .\install.ps1 status  -Role all
#   .\install.ps1 doctor
#   .\install.ps1 uninstall -Purge -Yes
#   .\install.ps1 rebuild-usage -Role all -Yes -ConfirmRebuildUsage
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('install', 'update', 'status', 'doctor', 'start', 'stop', 'restart', 'enable', 'disable', 'config', 'init-agents', 'uninstall', 'rebuild-usage', '')]
    [string]$Command = 'install',

    [Parameter(Position = 1)]
    [ValidateSet('get', 'set', '')]
    [string]$ConfigAction = '',

    [ValidateSet('serve', 'server', 'monitor', 'all', '')]
    [string]$Role = '',

    [switch]$Yes,
    [string]$Version = 'latest',
    [Alias('Server')]
    [string]$ServerUrl = '',
    [string]$Key = '',
    [string]$PairToken = '',
    [switch]$FromServer,
    [string]$Addr = '0.0.0.0:29125',
    [switch]$NoInitAgents,
    [switch]$NoEnable,
    [string]$LocalBin = '',
    [switch]$ForceConfig,
    [switch]$Force,
    [switch]$Purge,
    [switch]$ConfirmRebuildUsage,
    [string[]]$Set = @()
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
$Repo = if ($env:QINGYA_REPO) { $env:QINGYA_REPO } elseif ($env:AGENT_STATUS_REPO) { $env:AGENT_STATUS_REPO } else { 'ynlea/agent-status' }
$InstallRoot = if ($env:QINGYA_HOME) { $env:QINGYA_HOME } elseif ($env:AGENT_STATUS_HOME) { $env:AGENT_STATUS_HOME } else { Join-Path $env:LOCALAPPDATA 'agent-status' }
$BinDir = Join-Path $InstallRoot 'bin'
$QingyaBin = Join-Path $BinDir 'qingya.exe'
$ConfigDir = Join-Path $InstallRoot 'config'
$DataDir = Join-Path $InstallRoot 'data'
$LogDir = Join-Path $InstallRoot 'logs'
$StateDir = Join-Path $InstallRoot 'state'

function Write-Log([string]$Message) { Write-Host $Message }
function Write-Info([string]$Message) { Write-Host "  ›  $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message) { Write-Host "  ✓  $Message" -ForegroundColor Green }
function Write-Warn([string]$Message) { Write-Host "  !  $Message" -ForegroundColor Yellow }

# Windows PowerShell 5.1 的 Set-Content -Encoding UTF8 会写 BOM（EF BB BF），
# 配置文件（monitor.json / server.env）统一使用无 BOM UTF-8 写入。
function Write-Utf8NoBom([string]$Path, [string]$Content) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Write-Hr([string]$Char = '─') {
    $line = ($Char * 54)
    Write-Host "  $line" -ForegroundColor DarkGray
}

function Write-Step([string]$Message) {
    $script:UiStepCur = [int]$script:UiStepCur + 1
    Write-Host ""
    Write-Hr
    if ([int]$script:UiStepTotal -gt 0) {
        Write-Host ("  ● 步骤 {0}/{1}  {2}" -f $script:UiStepCur, $script:UiStepTotal, $Message) -ForegroundColor Magenta
    } else {
        Write-Host "  ●  $Message" -ForegroundColor Magenta
    }
    Write-Hr
}

function Write-Banner([string]$Title = '安装向导') {
    Write-Host ""
    Write-Host '  ╭──────────────────────────────────────────────────────╮' -ForegroundColor DarkCyan
    Write-Host '  │                                                      │' -ForegroundColor DarkCyan
    Write-Host '  │    ██████╗  ██╗   ██╗                                │' -ForegroundColor Cyan
    Write-Host '  │   ██╔═══██╗ ╚██╗ ██╔╝                                │' -ForegroundColor Cyan
    Write-Host '  │   ██║   ██║  ╚████╔╝   轻芽 Qingya (v2)              │' -ForegroundColor Blue
    Write-Host '  │   ██║▄▄ ██║   ╚██╔╝    会话监测 · 用量额度 · 单二进制 │' -ForegroundColor DarkBlue
    Write-Host '  │   ╚██████╔╝    ██║                                   │' -ForegroundColor Magenta
    Write-Host '  │    ╚══▀▀═╝     ╚═╝                                   │' -ForegroundColor DarkMagenta
    Write-Host '  │                                                      │' -ForegroundColor DarkCyan
    Write-Host ("  │   ▸ {0,-48} │" -f $Title) -ForegroundColor DarkCyan
    Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor DarkCyan
    Write-Host ""
}

function Write-Done([string]$Message = '完成', [string]$Dir = '') {
    Write-Host ""
    Write-Host '  ╭──────────────────────────────────────────────────────╮' -ForegroundColor Green
    Write-Host "  │  ✦  $Message" -ForegroundColor Green
    if ($Dir) { Write-Host "  │  目录  $Dir" -ForegroundColor DarkGray }
    Write-Host '  │  提示  agent-status status | update | doctor | uninstall' -ForegroundColor DarkGray
    Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor Green
    Write-Host ""
}

function Write-Kv([string]$KeyLabel, [string]$Value) {
    Write-Host ("  {0,-10} {1}" -f $KeyLabel, $Value) -ForegroundColor Gray
}

function Format-PrettyPath([string]$P) {
    if ($env:USERPROFILE -and $P.StartsWith($env:USERPROFILE, [System.StringComparison]::OrdinalIgnoreCase)) {
        return '~' + $P.Substring($env:USERPROFILE.Length)
    }
    if ($env:LOCALAPPDATA -and $P.StartsWith($env:LOCALAPPDATA, [System.StringComparison]::OrdinalIgnoreCase)) {
        return '%LOCALAPPDATA%' + $P.Substring($env:LOCALAPPDATA.Length)
    }
    return $P
}

function Write-PathLine([string]$KeyLabel, [string]$P) {
    Write-Host ("  {0,-10} " -f $KeyLabel) -NoNewline -ForegroundColor DarkGray
    Write-Host (Format-PrettyPath $P) -ForegroundColor Cyan
}

function Format-HumanSize([long]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Write-ProgressBar([long]$Current, [long]$Total) {
    $w = 36
    $pct = 0
    if ($Total -gt 0) { $pct = [math]::Min(100, [int](100.0 * $Current / $Total)) }
    $filled = [int]($w * $pct / 100)
    $bar = ('█' * $filled) + ('░' * ($w - $filled))
    $curS = Format-HumanSize $Current
    $totS = if ($Total -gt 0) { Format-HumanSize $Total } else { '?' }
    Write-Host ("`r  [{0}] {1,3}%  {2} / {3}   " -f $bar, $pct, $curS, $totS) -NoNewline -ForegroundColor Cyan
}

function Die([string]$Message) {
    Write-Host "  ✗  $Message" -ForegroundColor Red
    throw $Message
}

function Normalize-Role([string]$R) {
    switch ($R) {
        ''        { return '' }
        'serve'   { return 'server' }
        'server'  { return 'server' }
        'monitor' { return 'monitor' }
        'all'     { return 'all' }
        default   { Die "-Role 只能是 serve|server|monitor|all（收到: $R）" }
    }
}

function Normalize-ListenAddr([string]$A) {
    if ([string]::IsNullOrWhiteSpace($A)) { return '0.0.0.0:29125' }
    $t = $A.Trim()
    if ($t.StartsWith(':')) { return "0.0.0.0$t" }
    return $t
}

function Ensure-Dirs {
    @(
        $InstallRoot, $BinDir, $ConfigDir, $DataDir, $LogDir, $StateDir
    ) | ForEach-Object { New-Item -ItemType Directory -Force -Path $_ | Out-Null }
}

function Get-RandomKey {
    $bytes = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    -join ($bytes | ForEach-Object { $_.ToString('x2') })
}

function Test-Interactive {
    try { return [Environment]::UserInteractive -and -not $Yes } catch { return -not $Yes }
}

function Read-Prompt([string]$Message, [string]$Default = '') {
    if ($Default) {
        $ans = Read-Host "$Message [$Default]"
        if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
        return $ans
    }
    return Read-Host $Message
}

function Normalize-Version([string]$V) {
    if ([string]::IsNullOrWhiteSpace($V)) { return '' }
    $v = $V.Trim()
    if ($v.StartsWith('qingya ', [System.StringComparison]::OrdinalIgnoreCase)) {
        $v = $v.Substring(7).Trim()
    }
    if ($v.StartsWith('v') -or $v.StartsWith('V')) { $v = $v.Substring(1) }
    return $v
}

function Get-LocalBinaryVersion {
    if (-not (Test-Path $QingyaBin)) { return '' }
    try {
        $out = & $QingyaBin --version 2>$null
        if ($out -is [array]) { $out = $out | Select-Object -First 1 }
        $s = [string]$out
        if ([string]::IsNullOrWhiteSpace($s)) { return '' }
        if ($s -match 'error:|Usage:') { return '' }
        $s = $s.Trim()
        if ($s.StartsWith('qingya ', [System.StringComparison]::OrdinalIgnoreCase)) {
            $s = $s.Substring(7).Trim()
        }
        return $s
    } catch {
        return ''
    }
}

function Test-ShouldSkipUpdate([string]$Target) {
    if ($Force) { return $false }
    $local = Get-LocalBinaryVersion
    if ([string]::IsNullOrWhiteSpace($local) -or $local -eq 'dev') { return $false }
    $ln = Normalize-Version $local
    $tn = Normalize-Version $Target
    return ($ln -ne '' -and $tn -ne '' -and $ln -eq $tn)
}

function Get-ReleaseTag {
    if ($Version -ne 'latest') { return $Version }
    $headers = @{ 'User-Agent' = 'qingya-installer/2.0' }
    if ($env:GITHUB_TOKEN) { $headers['Authorization'] = "Bearer $env:GITHUB_TOKEN" }
    elseif ($env:GH_TOKEN) { $headers['Authorization'] = "Bearer $env:GH_TOKEN" }
    try {
        $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers $headers
        if (-not $rel.tag_name) { throw 'empty tag' }
        return $rel.tag_name
    } catch {
        if ("$_" -match 'rate limit') {
            Die 'GitHub API 限流。请用 -Version v2.0.0 指定版本，或设置 GITHUB_TOKEN / GH_TOKEN 环境变量。'
        }
        Die "无法获取 $Repo 的最新 Release（请确认仓库已公开且已发版）"
    }
}

function Get-PidPath([string]$RoleName) {
    Join-Path $StateDir ("$RoleName.pid")
}

function Get-TaskName([string]$RoleName) {
    if ($RoleName -eq 'server') { return 'QingyaServer' }
    return 'QingyaMonitor'
}

function Get-LegacyTaskName([string]$RoleName) {
    if ($RoleName -eq 'server') { return 'AgentStatusServer' }
    return 'AgentStatusMonitor'
}

function Test-RoleRunning([string]$RoleName) {
    $pidPath = Get-PidPath $RoleName
    if (Test-Path $pidPath) {
        $old = Get-Content $pidPath -ErrorAction SilentlyContinue
        if ($old) {
            $p = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
            if ($p) { return $true }
        }
    }
    return $false
}

function Stop-RoleProcesses([string]$RoleName) {
    $subcmd = if ($RoleName -eq 'server') { 'serve' } else { 'monitor' }
    $legacyProcName = if ($RoleName -eq 'server') { 'agent-status-server' } else { 'agent-status-monitor' }
    $legacyExe = Join-Path $BinDir ($legacyProcName + '.exe')
    $stopped = $false

    $pidPath = Get-PidPath $RoleName
    if (Test-Path $pidPath) {
        $old = Get-Content $pidPath -ErrorAction SilentlyContinue
        if ($old) {
            $p = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
            if ($p) {
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                $stopped = $true
            }
        }
        Remove-Item $pidPath -Force -ErrorAction SilentlyContinue
    }

    # 仅按完整路径 + 子命令停止本安装目录下的 qingya.exe，绝不误杀桌面 GUI 主程序 Qingya\qingya.exe
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            ($_.ExecutablePath -and ($_.ExecutablePath -ieq $QingyaBin) -and ($_.CommandLine -match "\b$subcmd\b")) -or
            ($_.ExecutablePath -and ($_.ExecutablePath -ieq $legacyExe))
        } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            $stopped = $true
        }

    Get-Process -Name $legacyProcName -ErrorAction SilentlyContinue | ForEach-Object {
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        $stopped = $true
    }

    if ($stopped) {
        Write-Info "已停止运行中的 $RoleName"
        Start-Sleep -Milliseconds 400
    }
}

function Stop-AllManagedQingyaProcesses {
    # Windows 不允许覆盖正在运行的 exe，替换单二进制 qingya.exe 前需先停止本目录下的全部受管进程
    $stopped = $false
    foreach ($r in @('server', 'monitor')) {
        $pidPath = Get-PidPath $r
        if (Test-Path $pidPath) {
            $old = Get-Content $pidPath -ErrorAction SilentlyContinue
            if ($old) {
                $p = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
                if ($p) {
                    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                    $stopped = $true
                }
            }
            Remove-Item $pidPath -Force -ErrorAction SilentlyContinue
        }
    }
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ExecutablePath -and (
                ($_.ExecutablePath -ieq $QingyaBin) -or
                ($_.ExecutablePath -ieq (Join-Path $BinDir 'agent-status-server.exe')) -or
                ($_.ExecutablePath -ieq (Join-Path $BinDir 'agent-status-monitor.exe'))
            )
        } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
            $stopped = $true
        }
    if ($stopped) {
        Write-Info '已释放受管 qingya.exe 文件锁'
        Start-Sleep -Milliseconds 500
    }
}

function Remove-LegacyServices([string]$RoleName) {
    $legacyTask = Get-LegacyTaskName $RoleName
    $legacyName = if ($RoleName -eq 'server') { 'agent-status-server' } else { 'agent-status-monitor' }
    $legacyExe = Join-Path $BinDir ($legacyName + '.exe')
    $cleaned = $false

    try {
        $existingTask = Get-ScheduledTask -TaskName $legacyTask -ErrorAction SilentlyContinue
        if ($existingTask) {
            Unregister-ScheduledTask -TaskName $legacyTask -Confirm:$false -ErrorAction SilentlyContinue
            $cleaned = $true
        }
    } catch {}

    Get-Process -Name $legacyName -ErrorAction SilentlyContinue | ForEach-Object {
        Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        $cleaned = $true
    }
    foreach ($f in @($legacyExe, "$legacyExe.bak")) {
        if (Test-Path $f) {
            Remove-Item $f -Force -ErrorAction SilentlyContinue
            $cleaned = $true
        }
    }
    if ($cleaned) {
        Write-Ok "已清理旧版 Go 计划任务与二进制 ($legacyTask)"
    }
}

function Copy-BinaryWithRetry([string]$Src, [string]$Dest, [int]$Retries = 5) {
    $last = $null
    for ($i = 1; $i -le $Retries; $i++) {
        try {
            Copy-Item $Src $Dest -Force -ErrorAction Stop
            return
        } catch {
            $last = $_
            Start-Sleep -Milliseconds (300 * $i)
        }
    }
    throw "无法写入 $Dest（文件仍被占用）。请先关闭该目录下的 qingya.exe 进程后重试。`n$last"
}

function Install-Binary {
    $dest = $QingyaBin

    if (Test-Path $dest) {
        Stop-AllManagedQingyaProcesses
    }

    if ($LocalBin) {
        $src = Join-Path $LocalBin 'qingya.exe'
        if (-not (Test-Path $src)) {
            $src = Join-Path $LocalBin 'qingya-windows-amd64.exe'
        }
        if (-not (Test-Path $src)) { Die "本地二进制不存在于: $LocalBin（需 qingya.exe 或 qingya-windows-amd64.exe）" }
        if (Test-Path $dest) {
            Copy-Item $dest "$dest.bak" -Force -ErrorAction SilentlyContinue
            Write-Info "已备份 $(Format-PrettyPath "$dest.bak")"
        }
        Copy-BinaryWithRetry $src $dest
        Write-PathLine '安装到' $dest
        Write-Ok '单二进制 qingya.exe 就绪（本地文件）'
        return
    }

    if ($FromServer) {
        if (-not $ServerUrl) { Die '-FromServer 需要指定 -ServerUrl（或 -Server）' }
        $arch = 'amd64'
        $asset = "qingya-windows-$arch.exe"
        $url = "$($ServerUrl.TrimEnd('/'))/api/v2/releases/download?version=$Version&os=windows&arch=$arch&proxy=1"
        $tmp = Join-Path $env:TEMP $asset
        Write-Host ("  {0,-10} {1}  " -f '资源', $asset) -NoNewline -ForegroundColor DarkGray
        Write-Host "(server:$Version)" -ForegroundColor Magenta
        $headers = @{ 'User-Agent' = 'qingya-installer/2.0' }
        if ($Key) { $headers['Authorization'] = "Bearer $Key" }
        $resp = Invoke-WebRequest -Uri $url -Headers $headers -OutFile $tmp -PassThru -UseBasicParsing
        $expectedSha = ''
        if ($resp -and $resp.Headers) {
            if ($resp.Headers['X-Checksum-SHA256']) {
                $expectedSha = ([string]$resp.Headers['X-Checksum-SHA256']).Trim().ToLower()
            } elseif ($resp.Headers['X-Content-SHA256']) {
                $expectedSha = ([string]$resp.Headers['X-Content-SHA256']).Trim().ToLower()
            }
        }
        if ($expectedSha) {
            $actualSha = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLower()
            if ($actualSha -ne $expectedSha) {
                Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                Die "下载文件 SHA256 校验失败: 期望 $expectedSha 实际 $actualSha"
            }
            Write-Ok 'SHA256 校验通过'
        }
        if (Test-Path $dest) {
            Copy-Item $dest "$dest.bak" -Force -ErrorAction SilentlyContinue
            Write-Info "已备份 $(Format-PrettyPath "$dest.bak")"
        }
        Stop-AllManagedQingyaProcesses
        Copy-BinaryWithRetry $tmp $dest
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        Write-PathLine '安装到' $dest
        Write-Ok '单二进制 qingya.exe 就绪（服务端转发）'
        return
    }

    $tag = Get-ReleaseTag
    $asset = 'qingya-windows-amd64.exe'
    $url = "https://github.com/$Repo/releases/download/$tag/$asset"
    $tmp = Join-Path $env:TEMP $asset
    Write-Host ("  {0,-10} {1}  " -f '资源', $asset) -NoNewline -ForegroundColor DarkGray
    Write-Host "($tag)" -ForegroundColor Magenta
    Write-PathLine '目标' $tmp
    Write-Host ("  {0,-10} " -f '来源') -NoNewline -ForegroundColor DarkGray
    Write-Host $url -ForegroundColor DarkGray

    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.UserAgent = 'qingya-installer/2.0'
        $req.Method = 'GET'
        $resp = $req.GetResponse()
        $total = $resp.ContentLength
        $stream = $resp.GetResponseStream()
        $fs = [System.IO.File]::Open($tmp, [System.IO.FileMode]::Create)
        $buffer = New-Object byte[] (256KB)
        $read = 0L
        $cur = 0L
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $fs.Write($buffer, 0, $read)
            $cur += $read
            if ($total -gt 0) { Write-ProgressBar $cur $total }
        }
        $fs.Close(); $stream.Close(); $resp.Close()
        if ($total -gt 0) {
            Write-ProgressBar $cur $total
            Write-Host ""
        }
        Write-Ok ("下载完成  {0}" -f (Format-HumanSize $cur))
    } catch {
        Write-Info '改用 Invoke-WebRequest 下载...'
        Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
        $cur = (Get-Item $tmp).Length
        Write-Ok ("下载完成  {0}" -f (Format-HumanSize $cur))
    }

    if (Test-Path $dest) {
        Copy-Item $dest "$dest.bak" -Force -ErrorAction SilentlyContinue
        Write-Info "已备份 $(Format-PrettyPath "$dest.bak")"
    }
    Stop-AllManagedQingyaProcesses
    Copy-BinaryWithRetry $tmp $dest
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    Write-PathLine '安装到' $dest
    Write-Ok '单二进制 qingya.exe 就绪'
}

function Read-ServerEnvValue([string]$Suffix) {
    $envPath = Join-Path $ConfigDir 'server.env'
    if (-not (Test-Path $envPath)) { return '' }
    $lines = Get-Content $envPath
    foreach ($prefix in @("QINGYA_$Suffix=", "AGENT_STATUS_$Suffix=")) {
        $line = $lines | Where-Object { $_.StartsWith($prefix) } | Select-Object -First 1
        if ($line) { return $line.Substring($prefix.Length).Trim() }
    }
    return ''
}

function Migrate-ServerEnvIfNeeded {
    $path = Join-Path $ConfigDir 'server.env'
    if (-not (Test-Path $path)) { return }
    $rawLines = Get-Content $path
    if ($rawLines | Where-Object { $_ -match '^QINGYA_KEY=' }) {
        $curAddr = Read-ServerEnvValue 'ADDR'
        $normAddr = Normalize-ListenAddr $curAddr
        $changed = $false
        $updated = $rawLines
        if ($curAddr -and ($curAddr -ne $normAddr)) {
            $updated = $updated | ForEach-Object {
                if ($_ -match '^QINGYA_ADDR=') { "QINGYA_ADDR=$normAddr" } else { $_ }
            }
            $changed = $true
        }
        # 清理旧版价表同步关闭项，迁移至 QINGYA_AUTO_PRICING_* 默认开启语义
        if ($updated | Where-Object { $_ -match '^QINGYA_PRICING_(LITELLM_)?SYNC=' }) {
            $updated = $updated | Where-Object { $_ -notmatch '^QINGYA_PRICING_(LITELLM_)?SYNC=' }
            $changed = $true
            Write-Ok '已清理旧版 QINGYA_PRICING_* 开关，恢复默认自动同步价表'
        }
        if ($changed) {
            Write-Utf8NoBom $path (($updated -join [Environment]::NewLine) + [Environment]::NewLine)
        }
        return
    }
    if (-not ($rawLines | Where-Object { $_ -match '^AGENT_STATUS_' })) { return }

    Copy-Item $path ("$path.v1.bak-{0:yyyyMMddHHmmss}" -f (Get-Date)) -Force
    $oldAddr = Normalize-ListenAddr (Read-ServerEnvValue 'ADDR')
    $oldKey = Read-ServerEnvValue 'KEY'
    $oldDb = Read-ServerEnvValue 'DB'
    $oldSecret = Read-ServerEnvValue 'SECRET_KEY'
    $oldPub = Read-ServerEnvValue 'PUBLIC_URL'
    $oldRepo = Read-ServerEnvValue 'RELEASE_REPO'
    $oldCache = Read-ServerEnvValue 'RELEASE_CACHE_DIR'
    if ([string]::IsNullOrWhiteSpace($oldDb) -or $oldDb.EndsWith('agent-status.db', [System.StringComparison]::OrdinalIgnoreCase)) {
        $oldDb = Join-Path $DataDir 'qingya.db'
    }

    $out = @(
        "QINGYA_ADDR=$oldAddr"
        "QINGYA_KEY=$oldKey"
        "QINGYA_DB=$oldDb"
    )
    if ($oldSecret) { $out += "QINGYA_SECRET_KEY=$oldSecret" }
    if ($oldPub) { $out += "QINGYA_PUBLIC_URL=$oldPub" }
    if ($oldRepo) { $out += "QINGYA_RELEASE_REPO=$oldRepo" }
    if ($oldCache) { $out += "QINGYA_RELEASE_CACHE_DIR=$oldCache" }
    Write-Utf8NoBom $path (($out -join [Environment]::NewLine) + [Environment]::NewLine)
    Write-Ok '已将旧版 server.env 迁移至 v2 QINGYA_* 环境变量（原文件已备份）'
}

function Write-ServerEnv([string]$KeyValue, [string]$AddrValue) {
    $path = Join-Path $ConfigDir 'server.env'
    $normAddr = Normalize-ListenAddr $AddrValue
    if ((Test-Path $path) -and -not $ForceConfig) {
        Migrate-ServerEnvIfNeeded
        Write-PathLine '保留配置' $path
        return
    }
    if (Test-Path $path) {
        Copy-Item $path ("$path.bak-{0:yyyyMMddHHmmss}" -f (Get-Date)) -Force
    }
    $db = Join-Path $DataDir 'qingya.db'
    $content = @"
QINGYA_ADDR=$normAddr
QINGYA_KEY=$KeyValue
QINGYA_DB=$db
"@
    Write-Utf8NoBom $path $content
    Write-PathLine '写入' $path
    Write-Ok '配置已就绪'
}

function Write-MonitorJson([string]$Url, [string]$KeyValue) {
    $path = Join-Path $ConfigDir 'monitor.json'
    if ((Test-Path $path) -and -not $ForceConfig) {
        # 旧配置未显式写入 usage_enabled 时回填开启，保持旧版默认采集用量行为。
        try {
            $legacy = Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($legacy -and $legacy.PSObject.Properties.Name -notcontains 'usage_enabled') {
                $legacy | Add-Member -NotePropertyName usage_enabled -NotePropertyValue $true
                Write-Utf8NoBom $path ($legacy | ConvertTo-Json)
            }
        } catch {}
        Write-PathLine '保留配置' $path
        return
    }
    if (Test-Path $path) {
        Copy-Item $path ("$path.bak-{0:yyyyMMddHHmmss}" -f (Get-Date)) -Force
    }
    $machine = $env:COMPUTERNAME
    $obj = [ordered]@{
        server_url           = $Url
        key                  = $KeyValue
        machine_id           = $machine
        machine_name         = $machine
        platform             = 'windows'
        report_interval_sec  = 60
        codex_file_watch     = $true
        codex_sessions_dir   = ''
        mcp_enabled          = $true
        skills_enabled       = $true
        usage_enabled        = $true
    }
    Write-Utf8NoBom $path ($obj | ConvertTo-Json)
    Write-PathLine '写入' $path
    Write-Ok '配置已就绪'
}

function Get-StartInfo([string]$RoleName) {
    if ($RoleName -eq 'server') {
        $envFile = Join-Path $ConfigDir 'server.env'
        if (-not (Test-Path $envFile)) { Die "缺少文件 $envFile" }
        Migrate-ServerEnvIfNeeded
        Get-Content $envFile | ForEach-Object {
            if ($_ -match '^\s*#' -or $_ -match '^\s*$') { return }
            $k, $v = $_ -split '=', 2
            $k = $k.Trim()
            $v = $v.Trim()
            if ($k -eq 'QINGYA_ADDR' -or $k -eq 'AGENT_STATUS_ADDR') {
                $v = Normalize-ListenAddr $v
            }
            Set-Item -Path "Env:$k" -Value $v
        }
        if (-not $env:QINGYA_ADDR -and $env:AGENT_STATUS_ADDR) { $env:QINGYA_ADDR = Normalize-ListenAddr $env:AGENT_STATUS_ADDR }
        if (-not $env:QINGYA_KEY -and $env:AGENT_STATUS_KEY) { $env:QINGYA_KEY = $env:AGENT_STATUS_KEY }
        if (-not $env:QINGYA_DB -and $env:AGENT_STATUS_DB) { $env:QINGYA_DB = $env:AGENT_STATUS_DB }
        return @{ FilePath = $QingyaBin; ArgumentList = @('serve'); Log = (Join-Path $LogDir 'server.log') }
    }
    $cfg = Join-Path $ConfigDir 'monitor.json'
    return @{ FilePath = $QingyaBin; ArgumentList = @('monitor', '--config', $cfg); Log = (Join-Path $LogDir 'monitor.log') }
}

function Start-Role([string]$RoleName) {
    if (-not (Test-Path $QingyaBin)) { Die "单二进制不存在: $QingyaBin" }
    $pidPath = Get-PidPath $RoleName
    if (Test-Path $pidPath) {
        $old = Get-Content $pidPath -ErrorAction SilentlyContinue
        if ($old) {
            $p = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
            if ($p) {
                Write-Log "$RoleName 已在运行 pid=$old"
                return
            }
        }
    }
    $info = Get-StartInfo $RoleName
    $logOut = $info.Log
    $logErr = [System.IO.Path]::ChangeExtension($logOut, '.err.log')
    if ($logOut -eq $logErr) { $logErr = "$logOut.err" }
    New-Item -ItemType Directory -Force -Path (Split-Path $logOut) | Out-Null
    $prevQyPid = $env:QINGYA_PID_FILE
    $prevLegacyPid = $env:AGENT_STATUS_PID_FILE
    $env:QINGYA_PID_FILE = $pidPath
    $env:AGENT_STATUS_PID_FILE = $pidPath
    try {
        $p = Start-Process -FilePath $info.FilePath -ArgumentList $info.ArgumentList -WorkingDirectory $InstallRoot `
            -WindowStyle Hidden -PassThru -RedirectStandardOutput $logOut -RedirectStandardError $logErr
    } finally {
        if ($null -eq $prevQyPid) { Remove-Item Env:QINGYA_PID_FILE -ErrorAction SilentlyContinue } else { $env:QINGYA_PID_FILE = $prevQyPid }
        if ($null -eq $prevLegacyPid) { Remove-Item Env:AGENT_STATUS_PID_FILE -ErrorAction SilentlyContinue } else { $env:AGENT_STATUS_PID_FILE = $prevLegacyPid }
    }
    Set-Content -Path $pidPath -Value $p.Id -Encoding ascii
    Write-Log "已启动 $RoleName pid=$($p.Id)"
}

function Stop-Role([string]$RoleName) {
    Stop-RoleProcesses $RoleName
    Write-Log "已停止 $RoleName"
}

function Write-HiddenRoleLauncher {
    $path = Join-Path $BinDir 'run-role-hidden.ps1'
    $content = @'
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('server', 'monitor')]
    [string]$Role,

    [Parameter(Mandatory = $true)]
    [string]$InstallRoot
)
$ErrorActionPreference = 'Stop'
$BinDir = Join-Path $InstallRoot 'bin'
$ConfigDir = Join-Path $InstallRoot 'config'
$LogDir = Join-Path $InstallRoot 'logs'
$StateDir = Join-Path $InstallRoot 'state'
New-Item -ItemType Directory -Force -Path $LogDir, $StateDir | Out-Null

function Get-PidPath([string]$RoleName) { Join-Path $StateDir ("$RoleName.pid") }
function Normalize-Addr([string]$A) {
    if ([string]::IsNullOrWhiteSpace($A)) { return '0.0.0.0:29125' }
    $t = $A.Trim()
    if ($t.StartsWith(':')) { return "0.0.0.0$t" }
    return $t
}

$pidPath = Get-PidPath $Role
if (Test-Path $pidPath) {
    $old = Get-Content $pidPath -ErrorAction SilentlyContinue
    if ($old) {
        $existing = Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue
        if ($existing) { exit 0 }
    }
}

$exe = Join-Path $BinDir 'qingya.exe'
if (-not (Test-Path $exe)) { exit 1 }

if ($Role -eq 'server') {
    $envFile = Join-Path $ConfigDir 'server.env'
    if (Test-Path $envFile) {
        Get-Content $envFile | ForEach-Object {
            if ($_ -match '^\s*#' -or $_ -match '^\s*$') { return }
            $k, $v = $_ -split '=', 2
            $k = $k.Trim()
            $v = $v.Trim()
            if ($k -eq 'QINGYA_ADDR' -or $k -eq 'AGENT_STATUS_ADDR') { $v = Normalize-Addr $v }
            Set-Item -Path "Env:$k" -Value $v
        }
    }
    if (-not $env:QINGYA_ADDR -and $env:AGENT_STATUS_ADDR) { $env:QINGYA_ADDR = Normalize-Addr $env:AGENT_STATUS_ADDR }
    if (-not $env:QINGYA_KEY -and $env:AGENT_STATUS_KEY) { $env:QINGYA_KEY = $env:AGENT_STATUS_KEY }
    if (-not $env:QINGYA_DB -and $env:AGENT_STATUS_DB) { $env:QINGYA_DB = $env:AGENT_STATUS_DB }
    $argsList = @('serve')
    $logOut = Join-Path $LogDir 'server.log'
} else {
    $cfg = Join-Path $ConfigDir 'monitor.json'
    $argsList = @('monitor', '--config', $cfg)
    $logOut = Join-Path $LogDir 'monitor.log'
}

$logErr = [System.IO.Path]::ChangeExtension($logOut, '.err.log')
if ($logOut -eq $logErr) { $logErr = "$logOut.err" }
$env:QINGYA_PID_FILE = $pidPath
$env:AGENT_STATUS_PID_FILE = $pidPath
$p = Start-Process -FilePath $exe -ArgumentList $argsList -WorkingDirectory $InstallRoot `
    -WindowStyle Hidden -PassThru -RedirectStandardOutput $logOut -RedirectStandardError $logErr
Set-Content -Path $pidPath -Value $p.Id -Encoding ascii
'@
    Write-Utf8NoBom $path $content
    return $path
}

function Enable-Role([string]$RoleName) {
    $task = Get-TaskName $RoleName
    $launcher = Write-HiddenRoleLauncher
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path $psExe)) { $psExe = 'powershell.exe' }
    # 通过隐藏 PowerShell 拉起 console 子系统 exe，避免登录时弹黑窗、关窗杀进程
    $arg = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Role {1} -InstallRoot "{2}"' -f $launcher, $RoleName, $InstallRoot
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $arg -WorkingDirectory $InstallRoot
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)
    try { $settings.Hidden = $true } catch {}
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    Write-Log "已启用开机任务 $task（无窗后台）"
}

function Disable-Role([string]$RoleName) {
    $task = Get-TaskName $RoleName
    $legacy = Get-LegacyTaskName $RoleName
    Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $legacy -Confirm:$false -ErrorAction SilentlyContinue
    Write-Log "已关闭开机任务 $task"
}

function Install-CliShim {
    try {
        New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
        $shimPath = Join-Path $BinDir 'agent-status.cmd'
        $shimContent = "@echo off`r`nsetlocal`r`npowershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0..\install.ps1`" %*`r`nexit /b %ERRORLEVEL%`r`n"
        Write-Utf8NoBom $shimPath $shimContent

        $normTarget = $BinDir.TrimEnd('\')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $parts = @()
        if ($userPath) {
            $parts = @($userPath -split ';' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
        $exists = $false
        foreach ($p in $parts) {
            if ($p.Trim().TrimEnd('\').Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase)) {
                $exists = $true
                break
            }
        }
        if (-not $exists) {
            $newUserPath = if ($parts.Count -gt 0) { ($parts + $normTarget) -join ';' } else { $normTarget }
            [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
            Write-Ok '已将命令目录写入用户 PATH（新开终端可直接运行 qingya 与 agent-status）'
        }
        if (-not (($env:Path -split ';') | Where-Object { $_.Trim().TrimEnd('\').Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase) })) {
            $env:Path = "$env:Path;$normTarget"
        }
        Write-PathLine '管理入口' $shimPath
        if (Test-Path $QingyaBin) { Write-PathLine 'CLI 入口' $QingyaBin }
    } catch {
        Write-Warn "写入全局命令失败: $_"
    }
}

function Uninstall-CliShim {
    try {
        $normTarget = $BinDir.TrimEnd('\')
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if (-not $userPath) { return }
        $parts = @($userPath -split ';' | Where-Object {
            (-not [string]::IsNullOrWhiteSpace($_)) -and
            (-not $_.Trim().TrimEnd('\').Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase))
        })
        [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
    } catch {
        Write-Warn "清理用户 PATH 失败: $_"
    }
}

function Expand-Roles([string]$R) {
    $norm = Normalize-Role $R
    if ([string]::IsNullOrWhiteSpace($norm) -or $norm -eq 'all') {
        $list = @()
        $hasServerTask = $false
        $hasMonitorTask = $false
        try { $hasServerTask = [bool](Get-ScheduledTask -TaskName 'QingyaServer' -ErrorAction SilentlyContinue) -or [bool](Get-ScheduledTask -TaskName 'AgentStatusServer' -ErrorAction SilentlyContinue) } catch {}
        try { $hasMonitorTask = [bool](Get-ScheduledTask -TaskName 'QingyaMonitor' -ErrorAction SilentlyContinue) -or [bool](Get-ScheduledTask -TaskName 'AgentStatusMonitor' -ErrorAction SilentlyContinue) } catch {}

        if ((Test-Path (Join-Path $ConfigDir 'server.env')) -or $hasServerTask -or (Test-Path (Join-Path $BinDir 'agent-status-server.exe'))) { $list += 'server' }
        if ((Test-Path (Join-Path $ConfigDir 'monitor.json')) -or $hasMonitorTask -or (Test-Path (Join-Path $BinDir 'agent-status-monitor.exe'))) { $list += 'monitor' }
        if ($list.Count -eq 0) { Die '尚未安装，请指定 -Role serve|monitor|all' }
        return $list
    }
    return @($norm)
}

function Detect-Claude {
    if (Get-Command claude -ErrorAction SilentlyContinue) { return $true }
    $p = Join-Path $env:USERPROFILE '.claude'
    return (Test-Path $p)
}

function Detect-Codex {
    if (Get-Command codex -ErrorAction SilentlyContinue) { return $true }
    $p = Join-Path $env:USERPROFILE '.codex'
    return (Test-Path $p)
}

function Init-Agents {
    $cfg = Join-Path $ConfigDir 'monitor.json'
    if (-not (Test-Path $QingyaBin)) { Die '单二进制 qingya.exe 不存在' }
    if (-not (Test-Path $cfg)) { Die "监测端配置不存在: $cfg" }

    $claudeOk = Detect-Claude
    $codexOk = Detect-Codex
    $claudeDir = Join-Path $env:USERPROFILE '.claude'
    $codexDir = Join-Path $env:USERPROFILE '.codex'

    Write-Host ''
    Write-Host '  ╭─ Agent 探测 ──────────────────────────────────────────╮' -ForegroundColor Magenta
    if ($claudeOk) {
        $p = if (Test-Path $claudeDir) { '  ' + (Format-PrettyPath $claudeDir) } else { '' }
        Write-Host ("  │  ●  Claude Code    已发现{0}" -f $p) -ForegroundColor Green
    } else {
        Write-Host '  │  ○  Claude Code    未发现' -ForegroundColor DarkGray
    }
    if ($codexOk) {
        $p = if (Test-Path $codexDir) { '  ' + (Format-PrettyPath $codexDir) } else { '' }
        Write-Host ("  │  ●  Codex          已发现{0}" -f $p) -ForegroundColor Green
    } else {
        Write-Host '  │  ○  Codex          未发现' -ForegroundColor DarkGray
    }
    Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor Magenta

    Write-Info '初始化已探测代理的状态监控 hooks/插件...'
    try {
        $out = & $QingyaBin setup --all --config $cfg 2>&1 | Out-String
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw $out }
        Write-Ok '多代理状态接入已完成（可用 qingya setup --detect 或 qingya doctor 查看详情）'
    } catch {
        Write-Warn "多代理状态接入初始化失败: $_"
    }
    if ($codexOk) {
        Write-Info 'Codex 走文件监听，无需额外 hooks'
    }
}

function Invoke-Doctor {
    if (-not (Test-Path $QingyaBin)) { Die '单二进制 qingya.exe 不存在，请先执行 install' }
    $cfg = Join-Path $ConfigDir 'monitor.json'
    if (Test-Path $cfg) {
        & $QingyaBin doctor --config $cfg
    } else {
        & $QingyaBin doctor
    }
}

function Show-Status {
    Write-Host ""
    Write-Host '  ╭──────────────────────────────────────────────────────╮' -ForegroundColor DarkCyan
    Write-Host '  │  系统状态                                             │' -ForegroundColor DarkCyan
    Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor DarkCyan
    $ver = Get-LocalBinaryVersion
    foreach ($r in Expand-Roles $Role) {
        Write-Host ""
        Write-Host "  ◆ $r" -ForegroundColor Magenta
        Write-Hr '·'
        if (Test-Path $QingyaBin) {
            Write-Kv '二进制' $QingyaBin
            if ($ver) { Write-Kv '版本' $ver }
        } else {
            Write-Kv '二进制' '缺失'
        }
        $pidPath = Get-PidPath $r
        if (Test-Path $pidPath) {
            $id = Get-Content $pidPath
            $p = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
            if ($p) { Write-Kv '进程' "● running  pid=$id" }
            else { Write-Kv '进程' "○ stale pid=$id" }
        } else {
            Write-Kv '进程' '○ stopped'
        }
        $taskName = Get-TaskName $r
        try {
            $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            if ($t) { Write-Kv '计划任务' "$taskName ($($t.State))" }
        } catch {}
        if ($r -eq 'server' -and (Test-Path (Join-Path $ConfigDir 'server.env'))) {
            Get-Content (Join-Path $ConfigDir 'server.env') | ForEach-Object {
                if ($_ -match '^(QINGYA|AGENT_STATUS)_KEY=') { Write-Kv 'KEY' '****' }
                elseif ($_ -match '^(QINGYA|AGENT_STATUS)_SECRET_KEY=') { Write-Kv 'SECRET' '****' }
                elseif ($_ -match '^(QINGYA|AGENT_STATUS)_ADDR=(.*)$') { Write-Kv 'ADDR' $Matches[2] }
                elseif ($_ -match '^(QINGYA|AGENT_STATUS)_DB=(.*)$') { Write-Kv 'DB' $Matches[2] }
            }
        }
        if ($r -eq 'monitor' -and (Test-Path (Join-Path $ConfigDir 'monitor.json'))) {
            $j = Get-Content (Join-Path $ConfigDir 'monitor.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.server_url) { Write-Kv 'URL' $j.server_url }
            $hostName = if ($j.machine_name) { $j.machine_name } else { $j.machine_id }
            if ($hostName) { Write-Kv '机器' $hostName }
            if ($j.platform) { Write-Kv '平台' $j.platform }
            Write-Kv 'KEY' '****'
        }
    }
    Write-Host ""
}

function Get-ExistingMonitorConfig {
    $path = Join-Path $ConfigDir 'monitor.json'
    if (-not (Test-Path $path)) { return $null }
    try { return (Get-Content $path -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-ExistingServerKey {
    return (Read-ServerEnvValue 'KEY')
}

function Invoke-PairingExchange {
    if ([string]::IsNullOrWhiteSpace($PairToken)) { return }
    if ([string]::IsNullOrWhiteSpace($ServerUrl)) { Die '使用 -PairToken 时必须同时指定 -ServerUrl（或 -Server）' }
    if ([string]::IsNullOrWhiteSpace($Role)) { $script:Role = 'monitor' }
    $script:Yes = $true
    $script:ForceConfig = $true
    $uri = "$($ServerUrl.TrimEnd('/'))/api/v2/pairing/exchange"
    $body = @{
        token        = $PairToken.Trim()
        machine_name = $env:COMPUTERNAME
        platform     = 'windows'
        arch         = 'amd64'
    } | ConvertTo-Json -Compress
    try {
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
        $resp = Invoke-RestMethod -Method Post -Uri $uri -ContentType 'application/json; charset=utf-8' -Body $bodyBytes
    } catch {
        Die "一次性配对失败（配对码无效或已过期）：$_"
    }
    if (-not $resp -or [string]::IsNullOrWhiteSpace([string]$resp.key)) {
        Die '一次性配对失败：服务端未返回有效密钥'
    }
    $script:Key = [string]$resp.key
    Write-Ok '已通过一次性配对码完成设备授权'
}

function Fill-Interactive {
    Invoke-PairingExchange
    $script:Role = Normalize-Role $Role
    if ([string]::IsNullOrWhiteSpace($Role)) {
        if (-not (Test-Interactive)) { Die '非交互安装请指定 -Role 与 -Yes' }
        Write-Host '  选择要安装的角色' -ForegroundColor White
        Write-Host '  ┌────────────────────────────────────────────────────┐' -ForegroundColor DarkGray
        Write-Host '  │  1  服务端 serve      接收上报 / WebSocket / API v2 │' -ForegroundColor DarkGray
        Write-Host '  │  2  监测端 monitor    扫描会话 / 用量 / 额度并上报  │' -ForegroundColor DarkGray
        Write-Host '  │  3  两者都装 all      本机完整部署（共用单二进制）  │' -ForegroundColor DarkGray
        Write-Host '  └────────────────────────────────────────────────────┘' -ForegroundColor DarkGray
        $c = Read-Prompt '请输入序号' '2'
        switch ($c) {
            '1' { $script:Role = 'server' }
            '2' { $script:Role = 'monitor' }
            '3' { $script:Role = 'all' }
            default { Die '无效选项' }
        }
    }

    $wantServer = $Role -eq 'server' -or $Role -eq 'all'
    $wantMonitor = $Role -eq 'monitor' -or $Role -eq 'all'
    $existingMon = Get-ExistingMonitorConfig
    $existingKey = Get-ExistingServerKey
    $keepMonitorCfg = $wantMonitor -and $existingMon -and -not $ForceConfig
    $keepServerCfg = $wantServer -and (Test-Path (Join-Path $ConfigDir 'server.env')) -and -not $ForceConfig

    if ($wantServer) {
        if ($keepServerCfg) {
            Write-Log '复用已有服务端配置'
            if (-not $Key -and $existingKey) { $script:Key = $existingKey }
        } else {
            if (-not $Key) {
                if ($existingKey) {
                    if (Test-Interactive) {
                        $script:Key = Read-Prompt '服务端密钥（留空沿用已有）' $existingKey
                    } else {
                        $script:Key = $existingKey
                    }
                } elseif (Test-Interactive) {
                    $script:Key = Read-Prompt '服务端密钥（留空则自动生成）' ''
                }
                if (-not $script:Key) { $script:Key = Get-RandomKey }
            }
            if (Test-Interactive -and -not $Yes) {
                $script:Addr = Read-Prompt '监听地址' $Addr
            }
            $script:Addr = Normalize-ListenAddr $Addr
        }
    }

    if ($wantMonitor) {
        $defaultUrl = if ($existingMon -and $existingMon.server_url) { [string]$existingMon.server_url } else { 'http://127.0.0.1:29125' }
        $defaultKey = ''
        if ($existingMon -and $existingMon.key) { $defaultKey = [string]$existingMon.key }
        if (-not $defaultKey -and $existingKey) { $defaultKey = $existingKey }
        if (-not $defaultKey -and $Key) { $defaultKey = $Key }

        if ($keepMonitorCfg) {
            Write-Log "复用已有监测端配置（$defaultUrl）"
            if (-not $ServerUrl) { $script:ServerUrl = $defaultUrl }
            if (-not $Key) { $script:Key = $defaultKey }
        } else {
            if (-not $ServerUrl) {
                if (Test-Interactive) {
                    $script:ServerUrl = Read-Prompt '服务端地址' $defaultUrl
                } else {
                    $script:ServerUrl = $defaultUrl
                }
            }
            if (-not $Key) {
                if (Test-Interactive) {
                    if ($defaultKey) {
                        $script:Key = Read-Prompt '共享密钥（留空沿用已有）' $defaultKey
                    } else {
                        $script:Key = Read-Prompt '共享密钥' ''
                    }
                } else {
                    $script:Key = $defaultKey
                }
            }
            if (-not $Key) { Die '安装监测端需要 -Key' }
        }
    }
}

function Invoke-Install {
    Write-Banner '安装向导'
    Ensure-Dirs
    Fill-Interactive
    $wantServer = $Role -eq 'server' -or $Role -eq 'all'
    $wantMonitor = $Role -eq 'monitor' -or $Role -eq 'all'

    # 若另一角色此前已在运行，替换单二进制 qingya.exe 后需自动拉回
    $restartOtherServer = (-not $wantServer) -and (Test-RoleRunning 'server')
    $restartOtherMonitor = (-not $wantMonitor) -and (Test-RoleRunning 'monitor')

    $script:UiStepCur = 0
    $script:UiStepTotal = 2
    if ($wantServer) { $script:UiStepTotal++ }
    if ($wantMonitor) { $script:UiStepTotal++ }
    if ($wantMonitor -and -not $NoInitAgents) { $script:UiStepTotal++ }

    Write-Step '安装单二进制 qingya.exe'
    if ($wantServer) { Remove-LegacyServices 'server' }
    if ($wantMonitor) { Remove-LegacyServices 'monitor' }
    Install-Binary

    if ($wantServer) {
        Write-Step '配置服务端 (qingya serve)'
        Write-ServerEnv $Key $Addr
        Write-Ok '服务端就绪'
    }
    if ($wantMonitor) {
        Write-Step '配置监测端 (qingya monitor)'
        Write-MonitorJson $ServerUrl $Key
        Write-Ok '监测端就绪'
    }

    Write-Step '启用并启动'
    if (-not $NoEnable) {
        if ($wantServer) { Enable-Role server; Start-Role server }
        if ($wantMonitor) { Enable-Role monitor; Start-Role monitor }
    } else {
        if ($wantServer) { Start-Role server }
        if ($wantMonitor) { Start-Role monitor }
    }
    if ($restartOtherServer) { Start-Role server }
    if ($restartOtherMonitor) { Start-Role monitor }
    Write-Ok '服务已启动'

    if ($wantMonitor -and -not $NoInitAgents) {
        Write-Step '初始化 Agent'
        try { Init-Agents } catch { Write-Warn "init-agents: $_" }
    }

    try {
        $dest = Join-Path $InstallRoot 'install.ps1'
        if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
            Copy-Item $PSCommandPath $dest -Force
        } else {
            $url = if ($FromServer -and $ServerUrl) { "$($ServerUrl.TrimEnd('/'))/api/v2/install.ps1" } else { "https://raw.githubusercontent.com/$Repo/main/scripts/install.ps1" }
            Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
        }
        Write-Ok "管理脚本: $dest"
    } catch {
        Write-Warn "无法保存 install.ps1: $_"
    }
    Install-CliShim

    Write-Done '安装完成' $InstallRoot
    Show-Status
}

function Invoke-Config {
    if (-not $ConfigAction) { $ConfigAction = 'get' }
    if ($ConfigAction -eq 'get') {
        foreach ($r in Expand-Roles $(if ($Role) { $Role } else { 'all' })) {
            if ($r -eq 'server') {
                $p = Join-Path $ConfigDir 'server.env'
                if (Test-Path $p) {
                    Get-Content $p | ForEach-Object {
                        if ($_ -match '^((QINGYA|AGENT_STATUS)_(SECRET_)?KEY=)') { "$($Matches[1])****" } else { $_ }
                    }
                }
            } else {
                $p = Join-Path $ConfigDir 'monitor.json'
                if (Test-Path $p) {
                    $j = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
                    $j.key = '****'
                    $j | ConvertTo-Json
                }
            }
        }
        return
    }

    $normRole = Normalize-Role $Role
    if (-not $normRole -or $normRole -eq 'all') { Die 'config set 需要 -Role serve|monitor' }
    if (-not $Set -or $Set.Count -eq 0) { Die 'config set 需要 -Set KEY=VALUE' }
    foreach ($pair in $Set) {
        $k, $v = $pair -split '=', 2
        if (-not $v -and $pair -notmatch '=') { Die "参数格式错误: $pair" }
        if ($normRole -eq 'server') {
            $p = Join-Path $ConfigDir 'server.env'
            if (-not (Test-Path $p)) { Die "缺少文件 $p" }
            Migrate-ServerEnvIfNeeded
            Copy-Item $p ("$p.bak-{0:yyyyMMddHHmmss}" -f (Get-Date)) -Force
            switch ($k) {
                { $_ -in @('key', 'QINGYA_KEY', 'AGENT_STATUS_KEY') } { $k = 'QINGYA_KEY' }
                { $_ -in @('secret-key', 'secret_key', 'QINGYA_SECRET_KEY', 'AGENT_STATUS_SECRET_KEY') } { $k = 'QINGYA_SECRET_KEY' }
                { $_ -in @('addr', 'QINGYA_ADDR', 'AGENT_STATUS_ADDR') } { $k = 'QINGYA_ADDR'; $v = Normalize-ListenAddr $v }
                { $_ -in @('db', 'QINGYA_DB', 'AGENT_STATUS_DB') } { $k = 'QINGYA_DB' }
                { $_ -in @('public-url', 'public_url', 'QINGYA_PUBLIC_URL', 'AGENT_STATUS_PUBLIC_URL') } { $k = 'QINGYA_PUBLIC_URL' }
            }
            $lines = Get-Content $p
            $found = $false
            $lines = $lines | ForEach-Object {
                if ($_ -match "^$k=") { $found = $true; "$k=$v" } else { $_ }
            }
            if (-not $found) { $lines += "$k=$v" }
            Write-Utf8NoBom $p (($lines -join [Environment]::NewLine) + [Environment]::NewLine)
            Write-Log "已更新 $p 的 $k"
        } else {
            $p = Join-Path $ConfigDir 'monitor.json'
            if (-not (Test-Path $p)) { Die "缺少文件 $p" }
            Copy-Item $p ("$p.bak-{0:yyyyMMddHHmmss}" -f (Get-Date)) -Force
            switch ($k) {
                'server-url' { $k = 'server_url' }
                'machine-id' { $k = 'machine_id' }
                'machine-name' { $k = 'machine_name' }
            }
            $j = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
            $j | Add-Member -NotePropertyName $k -NotePropertyValue $v -Force
            Write-Utf8NoBom $p ($j | ConvertTo-Json)
            Write-Log "已更新 $p 的 $k"
        }
    }
}

function Remove-ClaudeHooks {
    $settings = Join-Path $env:USERPROFILE '.claude\settings.json'
    if (-not (Test-Path $settings)) {
        Write-Info '未找到 Claude settings，跳过 hooks 清理'
        return
    }
    try {
        $doc = Get-Content $settings -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Warn "无法解析 Claude settings: $_"
        return
    }
    if (-not $doc.hooks) {
        Write-Info 'Claude settings 中无 hooks'
        return
    }
    $changed = 0
    $hookObj = $doc.hooks
    $props = @($hookObj.PSObject.Properties.Name)
    foreach ($event in $props) {
        $groups = @($hookObj.$event)
        if ($groups.Count -eq 0) { continue }
        $newGroups = @()
        foreach ($g in $groups) {
            if (-not $g.hooks) { $newGroups += $g; continue }
            $kept = @()
            foreach ($h in @($g.hooks)) {
                $cmd = [string]$h.command
                $isV2 = ($cmd -match 'qingya') -and ($cmd -match ' hook --agent ' -or $cmd -match ' statusline')
                $isV1 = ($cmd -match 'agent-status-monitor') -and ($cmd -match ' hook --agent ' -or $cmd -match 'claude-hook')
                if ($isV2 -or $isV1) {
                    $changed++
                    continue
                }
                $kept += $h
            }
            if ($kept.Count -gt 0) {
                $g.hooks = $kept
                $newGroups += $g
            }
        }
        if ($newGroups.Count -gt 0) {
            $hookObj | Add-Member -NotePropertyName $event -NotePropertyValue $newGroups -Force
        } else {
            $hookObj.PSObject.Properties.Remove($event)
        }
    }
    if ($changed -eq 0) {
        Write-Info 'Claude settings 中无 qingya / agent-status hooks'
        return
    }
    $bak = "$settings.qingya.uninstall.bak"
    Copy-Item $settings $bak -Force
    $doc.hooks = $hookObj
    Write-Utf8NoBom $settings ($doc | ConvertTo-Json -Depth 20)
    Write-PathLine '设置文件' $settings
    Write-PathLine '备份' $bak
    Write-Ok "已移除 $changed 条 qingya / agent-status hooks"
}

function Resolve-ServerDbPath {
    $db = Read-ServerEnvValue 'DB'
    if ([string]::IsNullOrWhiteSpace($db)) {
        $db = Join-Path $DataDir 'qingya.db'
    }
    return $db
}

function Resolve-UsageCursorPath {
    $cfg = Join-Path $ConfigDir 'monitor.json'
    $default = Join-Path $env:USERPROFILE '.agent-status\usage-cursors.json'
    if (-not (Test-Path $cfg)) { return $default }
    try {
        $obj = Get-Content $cfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($obj.usage_state_file -and [string]$obj.usage_state_file.Trim()) {
            return [string]$obj.usage_state_file.Trim()
        }
    } catch {}
    return $default
}

function Clear-UsageEventsDb([string]$DbPath) {
    if (-not (Test-Path $DbPath)) {
        Write-Info "服务端数据库不存在，跳过: $(Format-PrettyPath $DbPath)"
        return
    }
    $sqlite = Get-Command sqlite3.exe -ErrorAction SilentlyContinue
    if (-not $sqlite) { $sqlite = Get-Command sqlite3 -ErrorAction SilentlyContinue }
    if ($sqlite) {
        & $sqlite.Source $DbPath 'DELETE FROM usage_events;'
        if ($LASTEXITCODE -ne 0) { Die 'sqlite3 清理 usage_events 失败' }
        & $sqlite.Source $DbPath 'DELETE FROM usage_hourly_rollups;' 2>$null | Out-Null
        Write-Ok '已清空 usage_events 与预聚合表（sqlite3）'
        return
    }
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { $py = Get-Command python3 -ErrorAction SilentlyContinue }
    if ($py) {
        $code = @'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
try:
    for t in ("usage_events", "usage_hourly_rollups"):
        try:
            c.execute(f"DELETE FROM {t}")
        except sqlite3.OperationalError:
            pass
    c.commit()
finally:
    c.close()
'@
        & $py.Source -c $code $DbPath
        if ($LASTEXITCODE -ne 0) { Die 'python 清理 usage_events 失败' }
        Write-Ok '已清空 usage_events 与预聚合表（python）'
        return
    }
    Die '清理服务端用量需要 sqlite3 或 python'
}

function Invoke-RebuildUsage {
    Write-Banner '重建用量'
    $wantServer = $false
    $wantMonitor = $false
    $normRole = Normalize-Role $Role
    if ([string]::IsNullOrWhiteSpace($normRole) -or $normRole -eq 'all') {
        if (Test-Path (Join-Path $ConfigDir 'server.env')) { $wantServer = $true }
        if (Test-Path (Join-Path $ConfigDir 'monitor.json')) { $wantMonitor = $true }
    } elseif ($normRole -eq 'server') {
        $wantServer = $true
    } elseif ($normRole -eq 'monitor') {
        $wantMonitor = $true
    } else {
        Die 'rebuild-usage 的 -Role 只能是 serve|server|monitor|all'
    }
    if (-not $wantServer -and -not $wantMonitor) {
        Die '本机未检测到 server/monitor，无法重建用量'
    }

    $db = Resolve-ServerDbPath
    $cursor = Resolve-UsageCursorPath

    Write-Host '  ╭──────────────────────────────────────────────────────╮' -ForegroundColor Yellow
    Write-Host '  │  将执行（不可恢复）：                                 │' -ForegroundColor Yellow
    if ($wantServer) {
        Write-Host '  │  · 服务端清空 usage_events 与预聚合表                 │' -ForegroundColor Yellow
        Write-Host ("  │    DB  {0}" -f (Format-PrettyPath $db)) -ForegroundColor Yellow
    }
    if ($wantMonitor) {
        Write-Host '  │  · 删除监测端用量游标并重启 monitor                  │' -ForegroundColor Yellow
        Write-Host ("  │    游标  {0}" -f (Format-PrettyPath $cursor)) -ForegroundColor Yellow
    }
    Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor Yellow

    if ($Yes) {
        if (-not $ConfirmRebuildUsage) {
            Die '非交互重建用量请同时指定 -Yes 与 -ConfirmRebuildUsage'
        }
    } else {
        $ans = Read-Host '  确认删除用量数据并触发全盘重扫? [y/N]'
        if ($ans -notmatch '^(y|yes|Y)$') {
            Write-Info '已取消'
            return
        }
        $ans2 = Read-Host '  二次确认请输入 YES'
        if ($ans2 -ne 'YES') {
            Write-Info '已取消（未输入 YES）'
            return
        }
    }

    $script:UiStepCur = 0
    $script:UiStepTotal = 0
    if ($wantMonitor) { $script:UiStepTotal += 2 }
    if ($wantServer) { $script:UiStepTotal += 1 }
    if ($wantMonitor) { $script:UiStepTotal += 1 }

    if ($wantMonitor) {
        Write-Step '停止监测端'
        Stop-Role 'monitor'
        Write-Ok '监测端已停止'
    }
    if ($wantServer) {
        Write-Step '清空服务端 usage_events'
        Clear-UsageEventsDb $db
    }
    if ($wantMonitor) {
        Write-Step '删除用量游标'
        if (Test-Path $cursor) {
            Remove-Item -Force $cursor -ErrorAction SilentlyContinue
            Write-PathLine '已删除' $cursor
            Write-Ok '游标已删除'
        } else {
            Write-Info ("游标不存在，跳过: {0}" -f (Format-PrettyPath $cursor))
        }
        $legacy = Join-Path $env:USERPROFILE '.agent-status\usage-cursors.json'
        if (($cursor -ne $legacy) -and (Test-Path $legacy)) {
            Remove-Item -Force $legacy -ErrorAction SilentlyContinue
        }
        Write-Step '重启监测端以全盘重扫'
        if (Test-Path $QingyaBin) {
            Start-Role 'monitor'
            Write-Ok '监测端已启动'
        } else {
            Write-Warn '单二进制 qingya.exe 不存在，跳过启动'
        }
    }
    Write-Done '用量重建完成'
    Write-Info '新用量将按当前解析算法重新上报；请稍后在用量页查看'
}

function Invoke-Uninstall {
    Write-Banner '卸载'
    $normRole = Normalize-Role $Role
    $roles = @()
    if ([string]::IsNullOrWhiteSpace($normRole) -or $normRole -eq 'all') {
        $roles = @('server', 'monitor')
    } else {
        $roles = @($normRole)
    }

    if ($Purge) {
        Write-Host '  ╭──────────────────────────────────────────────────────╮' -ForegroundColor Yellow
        Write-Host '  │  将彻底删除：服务进程 / 计划任务 / 安装目录           │' -ForegroundColor Yellow
        Write-Host '  │  以及用量游标与编码代理 hooks                         │' -ForegroundColor Yellow
        Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor Yellow
        if (-not $Yes) {
            $ans = Read-Host '  确认彻底卸载并清理全部数据? [y/N]'
            if ($ans -notmatch '^(y|yes|Y)$') {
                Write-Info '已取消卸载'
                return
            }
        }
    } else {
        Write-Info '标准卸载：停止服务并移除开机任务，保留安装目录'
        Write-Info '彻底清理请加：-Purge -Yes'
    }

    $script:UiStepCur = 0
    $script:UiStepTotal = if ($Purge) { 5 } else { 2 }

    Write-Step '停止进程'
    foreach ($r in $roles) {
        Stop-Role $r
        Write-Ok "已停止 $r"
    }

    Write-Step '移除开机任务'
    foreach ($r in $roles) {
        Disable-Role $r
        Write-Ok "已移除任务 $(Get-TaskName $r)"
    }

    if ($Purge) {
        Write-Step '清理编码代理 hooks'
        if (Test-Path $QingyaBin) {
            try { & $QingyaBin setup --uninstall --all --config (Join-Path $ConfigDir 'monitor.json') 2>&1 | Out-Null } catch {}
        }
        Remove-ClaudeHooks

        Write-Step '删除安装目录'
        if (Test-Path $InstallRoot) {
            Stop-AllManagedQingyaProcesses
            Start-Sleep -Milliseconds 300
            Remove-Item -Recurse -Force $InstallRoot -ErrorAction SilentlyContinue
            if (Test-Path $InstallRoot) {
                Write-Warn "部分文件未能删除（可能仍被占用）：$InstallRoot"
            } else {
                Write-PathLine '已删除' $InstallRoot
                Write-Ok '安装目录已清理'
            }
        } else {
            Write-Info '安装目录不存在，跳过'
        }
        Uninstall-CliShim

        Write-Step '清理用量游标'
        $asHome = Join-Path $env:USERPROFILE '.agent-status'
        if (Test-Path $asHome) {
            Remove-Item -Recurse -Force $asHome -ErrorAction SilentlyContinue
            Write-PathLine '已删除' $asHome
            Write-Ok '用量游标目录已清理'
        } else {
            Write-Info '无 ~/.agent-status，跳过'
        }
    } else {
        Write-Info "已保留安装目录：$(Format-PrettyPath $InstallRoot)"
    }

    Write-Done '卸载完成'
}

function Invoke-Update {
    Write-Banner '更新单二进制 qingya.exe'
    $roles = Expand-Roles $(if ($Role) { $Role } else { 'all' })

    if ($FromServer) {
        $existingMon = Get-ExistingMonitorConfig
        if (-not $ServerUrl -and $existingMon -and $existingMon.server_url) { $script:ServerUrl = [string]$existingMon.server_url }
        if (-not $Key -and $existingMon -and $existingMon.key) { $script:Key = [string]$existingMon.key }
        $target = $Version
    } else {
        $target = Get-ReleaseTag
    }

    Write-Info "目标版本  $target"
    $script:UiStepCur = 0
    $script:UiStepTotal = 3

    Write-Step '检查本地版本'
    $local = Get-LocalBinaryVersion
    if ($local) { Write-Kv '本地' $local } else { Write-Kv '本地' '未知（未安装或旧版 Go 二进制）' }
    Write-Kv '目标' $target
    if (-not $FromServer -and (Test-ShouldSkipUpdate $target)) {
        Write-Ok "qingya.exe 已是最新（$local），无需更新"
        Write-Done '已是最新，无需更新'
        Show-Status
        return
    }

    Write-Step '停服并下载单二进制 qingya.exe'
    $allInstalled = Expand-Roles 'all'
    Stop-AllManagedQingyaProcesses
    foreach ($r in $roles) {
        Remove-LegacyServices $r
    }
    $prevVersion = $Version
    $script:Version = $target
    Install-Binary
    $script:Version = $prevVersion

    Write-Step '刷新任务并重启服务'
    foreach ($r in $allInstalled) {
        if ($r -eq 'server') { Migrate-ServerEnvIfNeeded }
        if (-not $NoEnable) { Enable-Role $r }
        Start-Role $r
    }
    Install-CliShim
    $local2 = Get-LocalBinaryVersion
    if ($local2) { Write-Ok "已更新 qingya.exe → $local2" } else { Write-Ok "已更新 qingya.exe → $target" }
    Write-Done '更新完成' $InstallRoot
    Show-Status
}

function Read-ActionMenu {
    Write-Banner '管理面板'
    Write-Host '  请选择操作' -ForegroundColor White
    Write-Host '  ╭──────────────────────────────────────────────────────╮' -ForegroundColor DarkGray
    Write-Host '  │  1  安装 / 升级  install                              │' -ForegroundColor DarkGray
    Write-Host '  │  2  更新二进制   update                               │' -ForegroundColor DarkGray
    Write-Host '  │  3  查看状态     status                               │' -ForegroundColor DarkGray
    Write-Host '  │  4  健康诊断     doctor                               │' -ForegroundColor DarkGray
    Write-Host '  │  5  启动服务     start                                │' -ForegroundColor DarkGray
    Write-Host '  │  6  停止服务     stop                                 │' -ForegroundColor DarkGray
    Write-Host '  │  7  重启服务     restart                              │' -ForegroundColor DarkGray
    Write-Host '  │  8  卸载         uninstall                            │' -ForegroundColor DarkGray
    Write-Host '  │  9  彻底清理     uninstall -Purge                     │' -ForegroundColor DarkGray
    Write-Host '  │  10 重建用量     rebuild-usage                        │' -ForegroundColor DarkGray
    Write-Host '  ╰──────────────────────────────────────────────────────╯' -ForegroundColor DarkGray
    $c = Read-Prompt '请输入序号' '1'
    switch ($c) {
        '1'  { return @{ Command = 'install'; Purge = $false } }
        '2'  { return @{ Command = 'update'; Purge = $false } }
        '3'  { return @{ Command = 'status'; Purge = $false } }
        '4'  { return @{ Command = 'doctor'; Purge = $false } }
        '5'  { return @{ Command = 'start'; Purge = $false } }
        '6'  { return @{ Command = 'stop'; Purge = $false } }
        '7'  { return @{ Command = 'restart'; Purge = $false } }
        '8'  { return @{ Command = 'uninstall'; Purge = $false } }
        '9'  { return @{ Command = 'uninstall'; Purge = $true } }
        '10' { return @{ Command = 'rebuild-usage'; Purge = $false } }
        default { Die "无效选项: $c" }
    }
}

if ([string]::IsNullOrWhiteSpace($Command)) { $Command = 'install' }

$noArgs = ($PSBoundParameters.Count -eq 0)
if ((Test-Interactive) -and $noArgs -and -not $Yes) {
    $pick = Read-ActionMenu
    $Command = $pick.Command
    if ($pick.Purge) { $Purge = $true }
    if ($Command -in @('update', 'status', 'start', 'stop', 'restart', 'enable', 'disable', 'uninstall', 'rebuild-usage') -and [string]::IsNullOrWhiteSpace($Role)) {
        $Role = 'all'
    }
}

switch ($Command) {
    'install'       { Invoke-Install }
    'update'        { Invoke-Update }
    'status'        { Show-Status }
    'doctor'        { Invoke-Doctor }
    'start'         { foreach ($r in Expand-Roles $Role) { Start-Role $r } }
    'stop'          { foreach ($r in Expand-Roles $Role) { Stop-Role $r } }
    'restart'       { foreach ($r in Expand-Roles $Role) { Stop-Role $r; Start-Role $r } }
    'enable'        { foreach ($r in Expand-Roles $Role) { Enable-Role $r } }
    'disable'       { foreach ($r in Expand-Roles $Role) { Disable-Role $r } }
    'config'        { Invoke-Config }
    'init-agents'   { Init-Agents }
    'uninstall'     { Invoke-Uninstall }
    'rebuild-usage' { Invoke-RebuildUsage }
    default         { Die "未知命令: $Command" }
}
