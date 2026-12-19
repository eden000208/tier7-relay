<#
  kernel\run.ps1 —— Tier7 内核守护（watchdog）
  ---------------------------------------------------------------------------
  职责：
    1) 从 kernel\local.json 读端口 / 证书 / 口令 / node 路径（不写死 28317）；
    2) 启动前先用 .NET 试加载 cert.pfx —— 口令错或 pfx 损坏时**不进重启循环**，
       直接写日志 + 退出，提示用户去跑 ⓪ 一键初始化（否则会 5 秒一次无限崩）；
    3) 环境变量必须在拉起子进程**之前**用 $env: 设好（子进程继承）；
    4) 启动 node.exe proxy.js <port> <pfx> <pass>，5 秒巡检，进程退出就重启；
    5) lock.txt 单实例锁；连续 5 次“起不来”就停手，不再刷屏。

  本机环境注意（已实测）：
    · Get-CimInstance 被拒 → 不用；Get-NetTCPConnection 可能漏报 → 端口存活以
      TCP  conect 探测为准，占用者用 netstat -ano 解析（wmic 已从 Win11 24H2 移除）。

  用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File kernel\run.ps1
    powershell ... -File kernel\run.ps1 -NoMessageBox     # 自动化/测试：不弹框
    powershell ... -File kernel\run.ps1 -Once             # 只拉起一次就退出（调试）

  退出码：
    0  正常退出（收到停止信号 / 已有守护在跑 / -Once 完成）
    1  意外错误（缺 proxy.js、无法启动 node.exe 等）
    2  端口（proxyPort 或 proxyPort+1）被**非本仓库**进程占用 —— 不换端口，直接退出
    3  local.json 缺失或未初始化（proxyPort=0）—— 请先 ⓪ 一键初始化
    4  证书 cert.pfx 缺失 / 口令不对 / 文件损坏 —— 请先 ⓪ 一键初始化
    5  找不到 node.exe —— 请先 ⓪ 一键初始化
    6  内核连续 5 次启动即崩 —— 已停止自动重启（保护）
#>
param(
  [switch]$NoMessageBox,
  [switch]$Once
)

# ---------------------------------------------------------------- 引导
$KernelDir = $PSScriptRoot
$CommonPath = Join-Path $KernelDir 'lib\Common.ps1'
if (-not (Test-Path -LiteralPath $CommonPath)) {
  Write-Host ('[x] 缺少公共库：' + $CommonPath)
  exit 1
}
. $CommonPath

$RunPath  = Join-Path $KernelDir 'run.ps1'
$LockPath = Join-Path $KernelDir 'lock.txt'
$KernelJs = Join-Path $KernelDir 'proxy.js'
$NetStat  = Join-Path $env:SystemRoot 'System32\netstat.exe'
if (-not (Test-Path -LiteralPath $NetStat)) { $NetStat = 'netstat.exe' }

$FastFailLimit   = 5      # 连续这么多次“启动即退”就停手
$FastFailSeconds = 12     # 存活时间短于这个秒数算“启动即退”
$RestartDelaySec = 5      # 巡检间隔

# ---------------------------------------------------------------- 端口探测
function Test-TcpPortOpen {
  # 用真实 TCP 连接判断端口是否有人接（比 Get-NetTCPConnection 可靠）
  param([int]$Port, [int]$TimeoutMs = 800, [string]$Address = '127.0.0.1')
  if ($Port -le 0) { return $false }
  $c = $null
  try {
    $c = New-Object System.Net.Sockets.TcpClient
    $t = $c.ConnectAsync($Address, $Port)
    if (-not $t.Wait($TimeoutMs)) { return $false }
    return [bool]$c.Connected
  } catch {
    return $false
  } finally {
    if ($c) { try { $c.Close() } catch { } }
  }
}

function Test-PortHeld {
  # 端口有人占（TCP 连得上，或 Get-NetTCPConnection 报监听）
  param([int]$Port)
  if ($Port -le 0) { return $false }
  if (Test-TcpPortOpen -Port $Port -TimeoutMs 800) { return $true }
  return (Test-PortListening -Port $Port)
}

function Get-NetstatPortPids {
  # netstat -ano 解析出占用该本地端口的 PID（去重）
  param([int]$Port)
  $result = @()
  if ($Port -le 0) { return $result }
  $lines = @()
  try { $lines = @(& $NetStat -ano 2>$null) } catch { return $result }
  foreach ($ln in $lines) {
    if (-not $ln) { continue }
    $s = $ln.ToString()
    if ($s -notmatch '^\s*TCP') { continue }
    $t = @($s.Trim() -split '\s+')
    if ($t.Count -lt 4) { continue }
    if ($t[1] -notmatch (':' + $Port + '$')) { continue }
    $rawPid = [string]$t[$t.Count - 1]
    $id = 0
    if (-not [int]::TryParse($rawPid, [ref]$id)) { continue }
    if ($id -le 0) { continue }
    if ($result -notcontains $id) { $result += $id }
  }
  return $result
}

function Get-PortHolderPid {
  param([int]$Port)
  $pids = Get-NetstatPortPids -Port $Port
  if ($pids.Count -eq 0) {
    $o = Get-PortOwner -Port $Port
    if ($o) { return [int]$o.Pid }
    return 0
  }
  return [int]$pids[0]
}

# ---------------------------------------------------------------- 路径判定
function ConvertTo-AsciiKey {
  # 中文按 1:1 压成 '?'，抵消不同代码页输出造成的差异
  param([string]$Text)
  if (-not $Text) { return '' }
  $sb = New-Object System.Text.StringBuilder
  foreach ($ch in $Text.ToCharArray()) {
    if ([int]$ch -lt 128) { [void]$sb.Append($ch) } else { [void]$sb.Append('?') }
  }
  return $sb.ToString()
}

function Test-InRepo {
  param([string]$Text, [string]$Dir = $KernelDir)
  if (-not $Text -or -not $Dir) { return $false }
  try {
    if ($Text.IndexOf($Dir, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    $a = ConvertTo-AsciiKey $Text
    $b = ConvertTo-AsciiKey $Dir
    if ($b.Length -gt 8 -and $a.IndexOf($b, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
  } catch { }
  return $false
}

function Test-OwnKernelPid {
  # 该 PID 是不是“本仓库 kernel\node.exe”
  param([int]$Id)
  if ($Id -le 0) { return $false }
  $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
  if (-not $p) { return $false }
  $path = ''
  try { $path = [string]$p.Path } catch { $path = '' }
  if ($path) { return (Test-InRepo $path) }
  return $false
}

function Get-HolderDescription {
  param([int]$Port)
  $id = Get-PortHolderPid -Port $Port
  if ($id -le 0) { return '未知进程' }
  $p = Get-Process -Id $id -ErrorAction SilentlyContinue
  if (-not $p) { return ('PID ' + $id) }
  return ($p.ProcessName + '（PID ' + $id + '）')
}

# ---------------------------------------------------------------- 锁 / 证书 / 进程
function Get-LockInfo {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return $null }
  $info = @{ pid = 0; port = 0; script = ''; written = [datetime]::MinValue }
  try {
    $info.written = (Get-Item -LiteralPath $Path -ErrorAction Stop).LastWriteTime
    $lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
  } catch { return $null }
  foreach ($ln in $lines) {
    if ($ln -match '^\s*pid\s*=\s*(\d+)') { $info.pid = [int]$Matches[1] }
    elseif ($ln -match '^\s*port\s*=\s*(\d+)') { $info.port = [int]$Matches[1] }
    elseif ($ln -match '^\s*script\s*=\s*(.+)$') { $info.script = ($Matches[1]).Trim() -replace '"', '' }
  }
  if ($info.pid -le 0) { return $null }
  return $info
}

function Test-WatchdogAlive {
  # lock.txt 的 PID 是否还是那个活的 PowerShell 守护（用启动时间排除 PID 复用）
  param($LockInfo)
  if (-not $LockInfo) { return $false }
  $p = Get-Process -Id $LockInfo.pid -ErrorAction SilentlyContinue
  if (-not $p) { return $false }
  if ($p.ProcessName -notmatch '^(powershell|pwsh)$') { return $false }
  try {
    $start = $p.StartTime
    if ($LockInfo.written -gt [datetime]::MinValue) {
      if ($start -lt $LockInfo.written.AddSeconds(-60)) { return $false }   # PID 被复用了
    }
  } catch { }
  return $true
}

function Remove-OwnLock {
  try {
    if (-not (Test-Path -LiteralPath $LockPath)) { return }
    $info = Get-LockInfo $LockPath
    if (-not $info) { Remove-Item -LiteralPath $LockPath -Force -ErrorAction SilentlyContinue; return }
    if ($info.pid -eq $PID) { Remove-Item -LiteralPath $LockPath -Force -ErrorAction SilentlyContinue }
  } catch { }
}

function Test-CertLoadable {
  # 与 proxy.js 的 https.createServer({pfx...}) 等价的前置校验。
  # 优先用 EphemeralKeySet：私钥只留在内存，不往用户密钥容器写东西
  #（默认标志会尝试持久化私钥，受限账户/沙箱下会抛 Access denied，误判成口令错）。
  param([string]$Path, [string]$Pass)
  $script:CertErr = ''
  $c = $null
  try {
    $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2(
      $Path, $Pass, [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    if ($c.Thumbprint) { return $true }
  } catch {
    $script:CertErr = $_.Exception.GetBaseException().Message
  } finally {
    if ($c) { try { $c.Reset() } catch { }; $c = $null }
  }
  # 老 .NET 不认 EphemeralKeySet 时退回默认标志
  try {
    $c = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($Path, $Pass)
    if ($c.Thumbprint) { return $true }
  } catch {
    $script:CertErr = $_.Exception.GetBaseException().Message
  } finally {
    if ($c) { try { $c.Reset() } catch { } }
  }
  return $false
}

function Start-Tier7Node {
  param([string]$Node, [int]$Port, [string]$Pfx, [string]$Pass)
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Node
  $psi.Arguments = '"proxy.js" ' + $Port + ' "' + $Pfx + '" "' + $Pass + '"'
  $psi.WorkingDirectory = $KernelDir
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  try { $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden } catch { }
  return [System.Diagnostics.Process]::Start($psi)
}

function Fail {
  param([int]$Code, [string]$Text)
  Write-Err $Text
  if (-not $NoMessageBox) { try { $null = Show-Tier7Message -Text $Text -Title 'Tier7' } catch { } }
  exit $Code
}

function Test-StopRequested {
  # stop.ps1 会删 lock.txt；删了就等于收到停止请求
  return (-not (Test-Path -LiteralPath $LockPath))
}

# ---------------------------------------------------------------- 主流程
try {
  Write-Step 'Tier7 内核守护启动'

  # 1) 单实例
  $lockNow = Get-LockInfo $LockPath
  if (Test-WatchdogAlive $lockNow) {
    Write-Info ('已有守护进程在运行（PID ' + $lockNow.pid + '），本实例直接退出')
    exit 0
  }

  # 2) 本机状态
  $local = Get-Tier7Local
  $port = [int]$local.proxyPort
  if ($port -le 0) {
    Fail 3 ('尚未初始化（local.json 里没有 proxyPort）。' + "`n`n请先双击「⓪ 一键初始化.cmd」。")
  }
  $adminPort = [int]$local.adminPort
  if ($adminPort -le 0) { $adminPort = $port + 1 }

  # 3) 证书前置校验 —— 口令错/文件坏就不进重启循环
  $pfx  = ''
  $pass = ''
  if ($local.cert) {
    if ($local.cert.PSObject.Properties.Name -contains 'pfx')  { $pfx  = [string]$local.cert.pfx }
    if ($local.cert.PSObject.Properties.Name -contains 'pass') { $pass = [string]$local.cert.pass }
  }
  if (-not $pfx) {
    Fail 4 ('本机证书还没有生成（local.json 里没有 cert.pfx）。' + "`n`n请先双击「⓪ 一键初始化.cmd」。")
  }
  if (-not (Test-Path -LiteralPath $pfx)) {
    Fail 4 ('证书文件不存在：' + $pfx + "`n`n请先双击「⓪ 一键初始化.cmd」重新生成证书。")
  }
  if (-not (Test-CertLoadable -Path $pfx -Pass $pass)) {
    Write-Tier7Log ('证书试加载失败（' + $script:CertErr + '），拒绝启动内核（避免无限崩溃循环）: ' + $pfx) 'error'
    Fail 4 ('证书口令不正确或 cert.pfx 已损坏：' + $pfx + "`n`n原因：" + $script:CertErr + "`n`n已停止启动内核（否则会 5 秒重启一次刷崩溃）。`n请先双击「⓪ 一键初始化.cmd」重新生成证书。")
  }
  Write-Ok '证书校验通过'

  # 4) node.exe
  $node = Get-Tier7NodePath
  if (-not $node) {
    Fail 5 ('找不到 node.exe。' + "`n`n请先双击「⓪ 一键初始化.cmd」（会自动下载 node.exe）。")
  }
  if (-not (Test-Path -LiteralPath $KernelJs)) {
    Fail 1 ('缺少内核文件 proxy.js：' + $KernelJs)
  }

  # 5) 端口 —— 固定不换（dashboard.html 写死 28318）
  $proxyBusy = Test-PortHeld -Port $port
  $adminBusy = Test-PortHeld -Port $adminPort
  $proxyOurs = $false
  if ($proxyBusy) {
    $ownerPid = Get-PortHolderPid -Port $port
    $proxyOurs = Test-OwnKernelPid -Id $ownerPid
  }
  if (($proxyBusy -or $adminBusy) -and (-not $proxyOurs)) {
    $busyPort = $port
    if (-not $proxyBusy) { $busyPort = $adminPort }
    $desc = Get-HolderDescription -Port $busyPort
    Fail 2 ('端口 ' + $busyPort + ' 被占用：' + $desc + "`n`n可能是旧版 Tier7 还在运行。请先双击「② 关闭Tier7.bat」，或手动关掉旧版后再试。`n（本程序不自动换端口；看板固定为 http://127.0.0.1:" + $adminPort + '/）')
  }

  # 6) 子进程环境变量（必须在拉起子进程之前设好，子进程继承）
  $mixedPort = 0
  if ($local.clash) {
    if ($local.clash.PSObject.Properties.Name -contains 'mixedPort') {
      try { $mixedPort = [int]$local.clash.mixedPort } catch { $mixedPort = 0 }
    }
  }
  $egress = ''
  if ($local.PSObject.Properties.Name -contains 'egress') { $egress = [string]$local.egress }
  if ($mixedPort -gt 0) {
    if (-not $egress) { $egress = 'direct,' + $mixedPort }
    elseif ($egress -notmatch ('(^|,)\s*' + $mixedPort + '\s*(,|$)')) { $egress = $egress + ',' + $mixedPort }
  } else {
    $egress = 'direct'
  }
  $env:HDT7_EGRESSES = $egress
  if ($mixedPort -gt 0) {
    # 借道本机 Clash 混合口；没有 mixedPort 就不设，保留 proxy.js 自己的默认值
    $env:HDT7_EGRESS_PROXY = '127.0.0.1:' + $mixedPort
  } else {
    Remove-Item Env:HDT7_EGRESS_PROXY -ErrorAction SilentlyContinue
  }
  $clashApi = ''; $clashSecret = ''; $clashGroup = ''
  if ($local.clash) {
    if ($local.clash.PSObject.Properties.Name -contains 'api')    { $clashApi    = [string]$local.clash.api }
    if ($local.clash.PSObject.Properties.Name -contains 'secret') { $clashSecret = [string]$local.clash.secret }
    if ($local.clash.PSObject.Properties.Name -contains 'group')  { $clashGroup  = [string]$local.clash.group }
  }
  if ($clashApi)    { $env:HDT7_CLASH_API    = $clashApi }
  if ($clashSecret) { $env:HDT7_CLASH_SECRET = $clashSecret }
  if ($clashGroup)  { $env:HDT7_CLASH_GROUP  = $clashGroup }
  Write-Tier7Log ('环境: EGRESSES=' + $egress + ' EGRESS_PROXY=' + [string]$env:HDT7_EGRESS_PROXY + ' CLASH_API=' + $clashApi + ' GROUP=' + $clashGroup) 'info'

  # 7) 单实例锁
  $lockBody = @(
    'pid=' + $PID,
    'started=' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'),
    'port=' + $port,
    'script=' + $RunPath
  ) -join "`r`n"
  try {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($LockPath, $lockBody + "`r`n", $utf8)
  } catch {
    Write-Warn ('写 lock.txt 失败（忽略）：' + $_.Exception.Message)
  }

  # 8) 守护循环
  $fastFails = 0
  $spawns = 0
  $stopReason = ''

  while ($true) {
    if (Test-StopRequested) { $stopReason = '收到停止信号（lock.txt 已删除）'; break }
    if ($Once -and $spawns -ge 1) { $stopReason = '-Once 已拉起一次'; break }

    $held = Test-PortHeld -Port $port
    if ($held) {
      $ownerPid = Get-PortHolderPid -Port $port
      if (Test-OwnKernelPid -Id $ownerPid) {
        Write-Info ('内核已在监听 127.0.0.1:' + $port + '（PID ' + $ownerPid + '），转入监控')
        Start-Sleep -Seconds $RestartDelaySec
        continue
      }
      $desc = Get-HolderDescription -Port $port
      Fail 2 ('端口 ' + $port + ' 被占用：' + $desc + "`n`n可能是旧版 Tier7 还在运行。请先双击「② 关闭Tier7.bat」后再试。")
    }

    # 拉起内核
    $spawns = $spawns + 1
    Write-Step ('拉起内核（第 ' + $spawns + ' 次）：' + $node + ' -> 127.0.0.1:' + $port)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = $null
    try {
      $proc = Start-Tier7Node -Node $node -Port $port -Pfx $pfx -Pass $pass
    } catch {
      $sw.Stop()
      $fastFails = $fastFails + 1
      Write-Err ('启动 node.exe 失败：' + $_.Exception.Message)
      Write-Tier7Log ('启动 node.exe 失败: ' + $_.Exception.Message) 'error'
      if ($fastFails -ge $FastFailLimit) {
        Fail 1 ('无法启动 node.exe（连续 ' + $fastFails + ' 次）。' + "`n`n请查看 kernel\log.txt；若 node.exe 被杀软隔离，请重新双击「⓪ 一键初始化.cmd」。")
      }
      Start-Sleep -Seconds $RestartDelaySec
      continue
    }

    # 等它退出，同时盯着停止信号
    while (-not $proc.HasExited) {
      Start-Sleep -Milliseconds 500
      if (Test-StopRequested) { break }
      if ($Once) { break }
    }

    $sw.Stop()
    if (Test-StopRequested) {
      Write-Info '收到停止信号，结束内核进程'
      try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
      try { [void]$proc.WaitForExit(3000) } catch { }
      $stopReason = '收到停止信号'
      break
    }
    if ($Once -and -not $proc.HasExited) {
      Write-Ok ('内核已拉起（PID ' + $proc.Id + '），-Once 模式退出（不守护）')
      $stopReason = '-Once 已拉起一次'
      break
    }

    $code = -1
    try { $code = [int]$proc.ExitCode } catch { $code = -1 }
    $lived = [math]::Round($sw.Elapsed.TotalSeconds, 1)

    if ($lived -lt $FastFailSeconds) {
      $fastFails = $fastFails + 1
      Write-Warn ('内核启动后 ' + $lived + ' 秒即退出（退出码 ' + $code + '），第 ' + $fastFails + '/' + $FastFailLimit + ' 次')
      Write-Tier7Log ('内核快速退出 code=' + $code + ' lived=' + $lived + 's') 'warn'
      if ($fastFails -ge $FastFailLimit) {
        Fail 6 ('内核连续 ' + $fastFails + ' 次启动即崩溃（最后一次退出码 ' + $code + '）。' + "`n`n已停止自动重启（避免无限刷崩溃）。`n请查看 kernel\log.txt 与 kernel\kernel2.log；`n常见原因：证书口令变了、端口被别人抢走、proxy.js 被改坏。`n先双击「⓪ 一键初始化.cmd」重新生成证书再试。")
      }
    } else {
      $fastFails = 0
      Write-Warn ('内核退出（退出码 ' + $code + '，存活 ' + $lived + ' 秒），' + $RestartDelaySec + ' 秒后重启')
    }

    Start-Sleep -Seconds $RestartDelaySec
  }

  Write-Info ('守护结束：' + $stopReason)
  exit 0
} finally {
  Remove-OwnLock
}
