<#
  kernel\open.ps1 —— ① 一键启动（由 bat 以隐藏窗口拉起，出错靠弹框说明）
  ---------------------------------------------------------------------------
  流程：
    1) 读 kernel\local.json；没初始化过（local.json / cert.pfx / node.exe 缺一样）
       → 调 kernel\init.ps1 -Quiet 自动补，失败弹框说原因；
    2) 调 lib\Clash.ps1 的 Start-ClashIfNeeded（缺 Clash 只告警，不阻断）；
    3) 拉起守护 kernel\run.ps1（隐藏窗口，单实例）；
    4) 轮询 proxyPort 最多 20 秒——**必须真的 TCP 连得上**才算就绪；
    5) 打开看板 http://127.0.0.1:<adminPort>/（= proxyPort+1，端口固定不换）。

  用法：
    powershell -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File kernel\open.ps1
    powershell ... -File kernel\open.ps1 -NoMessageBox    # 自动化/测试：不弹框

  退出码：
    0  看板已打开
    2  初始化失败 / 缺 kernel\init.ps1（首次使用请先 ⓪ 一键初始化）
    5  20 秒内内核没连上
    6  守护进程拉不起来 / 缺 kernel\run.ps1
    （run.ps1 以 2/3/4/5/6 退出时原样透传：2 端口占用 / 3 未初始化 / 4 证书 / 5 缺 node / 6 崩溃循环）
#>
param(
  [switch]$NoMessageBox
)

$KernelDir = $PSScriptRoot
$CommonPath = Join-Path $KernelDir 'lib\Common.ps1'
if (-not (Test-Path -LiteralPath $CommonPath)) {
  Write-Host ('[x] 缺少公共库：' + $CommonPath)
  exit 1
}
. $CommonPath

$RunPath  = Join-Path $KernelDir 'run.ps1'
$InitPath = Join-Path $KernelDir 'init.ps1'
$LockPath = Join-Path $KernelDir 'lock.txt'

$PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $PsExe)) { $PsExe = 'powershell.exe' }

function Fail {
  param([int]$Code, [string]$Text)
  Write-Err $Text
  if (-not $NoMessageBox) { try { $null = Show-Tier7Message -Text $Text -Title 'Tier7' } catch { } }
  exit $Code
}

function Test-TcpPortOpen {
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
  param([int]$Port)
  if ($Port -le 0) { return $false }
  if (Test-TcpPortOpen -Port $Port -TimeoutMs 800) { return $true }
  return (Test-PortListening -Port $Port)
}

function Get-LockPid {
  if (-not (Test-Path -LiteralPath $LockPath)) { return 0 }
  try {
    foreach ($ln in @(Get-Content -LiteralPath $LockPath -ErrorAction Stop)) {
      if ($ln -match '^\s*pid\s*=\s*(\d+)') { return [int]$Matches[1] }
    }
  } catch { }
  return 0
}

function Get-WatchdogPid {
  $wp = Get-LockPid
  if ($wp -le 0) { return 0 }
  $p = Get-Process -Id $wp -ErrorAction SilentlyContinue
  if (-not $p) { return 0 }
  if ($p.ProcessName -notmatch '^(powershell|pwsh)$') { return 0 }
  # 启动时间早于 lock.txt 太多 → PID 被复用，当成没在跑
  try {
    $written = (Get-Item -LiteralPath $LockPath -ErrorAction Stop).LastWriteTime
    if ($p.StartTime -lt $written.AddSeconds(-60)) { return 0 }
  } catch { }
  return $wp
}

function Get-RunFailText {
  param([int]$Code)
  if ($Code -eq 2) { return ('端口被占用 —— 可能是旧版 Tier7 还在运行。请先双击「② 关闭Tier7.bat」或关掉旧版后再试。') }
  if ($Code -eq 3) { return ('尚未完成初始化。请先双击「⓪ 一键初始化.cmd」。') }
  if ($Code -eq 4) { return ('证书缺失或口令不一致。请双击「⓪ 一键初始化.cmd」重新生成证书后再试。') }
  if ($Code -eq 5) { return ('找不到 node.exe。请双击「⓪ 一键初始化.cmd」（会自动下载）。') }
  if ($Code -eq 6) { return ('内核反复崩溃，已停止自动重启。请查看 kernel\log.txt 与 kernel\kernel2.log。') }
  return ('守护进程异常退出（退出码 ' + $Code + '）。请查看 kernel\log.txt。')
}

# ---------------------------------------------------------------- 主流程
Write-Step 'Tier7 启动'

$local  = Get-Tier7Local
$port   = [int]$local.proxyPort
$pfx    = ''
if ($local.cert) {
  if ($local.cert.PSObject.Properties.Name -contains 'pfx') { $pfx = [string]$local.cert.pfx }
}
$node   = Get-Tier7NodePath

$needInit = $false
if ($port -le 0) { $needInit = $true }
if (-not $pfx) { $needInit = $true }
elseif (-not (Test-Path -LiteralPath $pfx)) { $needInit = $true }
if (-not $node) { $needInit = $true }

if ($needInit) {
  if (-not (Test-Path -LiteralPath $InitPath)) {
    Fail 2 ('检测到尚未初始化，但缺少 kernel\init.ps1。' + "`n`n请重新解压完整安装包，或先双击「⓪ 一键初始化.cmd」。")
  }
  Write-Step '首次使用，正在初始化（下载 node / 生成证书 / 探测 Clash）'
  if (-not $NoMessageBox) {
    $hint = '首次启动需要先做一次性初始化：' + "`r`n" +
            '· 检查或下载 node.exe' + "`r`n" +
            '· 生成本机证书并装进「当前用户」根证书' + "`r`n" +
            '· 探测 Clash 与 HDT' + "`r`n`r`n" +
            '大约 1-2 分钟，期间请不要关闭。点「确定」开始。'
    try { $null = Show-Tier7Message -Text $hint -Title 'Tier7 首次初始化' } catch { }
  }
  $initArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $InitPath + '"'), '-Quiet')
  $initProc = $null
  try {
    $initProc = Start-Process -FilePath $PsExe -ArgumentList $initArgs -WindowStyle Hidden -PassThru -Wait
  } catch {
    Fail 2 ('无法运行 kernel\init.ps1：' + $_.Exception.Message)
  }
  $initRc = -1
  try { $initRc = [int]$initProc.ExitCode } catch { $initRc = -1 }
  Start-Sleep -Milliseconds 300
  $local = Get-Tier7Local
  $port  = [int]$local.proxyPort
  $pfx   = ''
  if ($local.cert) {
    if ($local.cert.PSObject.Properties.Name -contains 'pfx') { $pfx = [string]$local.cert.pfx }
  }
  $node = Get-Tier7NodePath
  if (($port -le 0) -or (-not $pfx) -or (-not (Test-Path -LiteralPath $pfx)) -or (-not $node)) {
    $why = '初始化没有完成（init.ps1 退出码 ' + $initRc + '）。'
    if (-not $node) { $why = $why + "`r`n· 缺少 node.exe（可能下载失败，检查网络/代理）" }
    if (($port -le 0) -or (-not $pfx) -or (-not (Test-Path -LiteralPath $pfx))) { $why = $why + "`r`n· 证书未生成" }
    Fail 2 ($why + "`r`n`r`n请双击「⓪ 一键初始化.cmd」查看详细报错。")
  }
  Write-Ok '初始化完成'
}

$adminPort = [int]$local.adminPort
if ($adminPort -le 0) { $adminPort = $port + 1 }

# Clash（缺失不阻断）
$clashLib = Join-Path $KernelDir 'lib\Clash.ps1'
if (Test-Path -LiteralPath $clashLib) {
  try {
    . $clashLib
    $fn = Get-Command 'Start-ClashIfNeeded' -ErrorAction SilentlyContinue
    if ($fn) {
      Write-Step '检查 Clash'
      try { $null = Start-ClashIfNeeded -WaitSec 12 } catch { Write-Warn ('Clash 启动/探测失败（忽略）：' + $_.Exception.Message) }
    } else {
      Write-Warn 'lib\Clash.ps1 未提供 Start-ClashIfNeeded，跳过'
    }
  } catch {
    Write-Warn ('加载 lib\Clash.ps1 失败（忽略）：' + $_.Exception.Message)
  }
} else {
  Write-Warn '未找到 lib\Clash.ps1（忽略；内核会按 local.json 直连或走 Clash 混合口）'
}

# 内核已经在跑就直接开看板，不用重启
$alreadyUp = Test-PortHeld -Port $port

# 守护进程
$watchProc = $null
if ($alreadyUp) {
  Write-Info ('内核已在运行（127.0.0.1:' + $port + '），直接打开看板')
} else {
  if (-not (Test-Path -LiteralPath $RunPath)) { Fail 6 ('缺少 kernel\run.ps1：' + $RunPath) }
  $watchPid = Get-WatchdogPid
  if ($watchPid -gt 0) {
    Write-Ok ('守护进程已在运行（PID ' + $watchPid + '）')
  } else {
    Write-Step '拉起守护进程'
    $runArgs = @('-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $RunPath + '"'))
    try {
      $watchProc = Start-Process -FilePath $PsExe -ArgumentList $runArgs -WindowStyle Hidden -PassThru
    } catch {
      Fail 6 ('无法拉起守护进程：' + $_.Exception.Message)
    }
  }
}

# 等内核：必须 TCP 真的连得上
$up = $alreadyUp
$runRc = -999
if (-not $up) {
  $deadline = (Get-Date).AddSeconds(20)
  while ((Get-Date) -lt $deadline) {
    if (Test-TcpPortOpen -Port $port -TimeoutMs 800) { $up = $true; break }
    if ($watchProc) {
      try {
        if ($watchProc.HasExited) {
          try { $runRc = [int]$watchProc.ExitCode } catch { $runRc = 1 }
          break
        }
      } catch { }
    }
    Start-Sleep -Milliseconds 600
  }
}

if (-not $up) {
  if ($runRc -ne -999 -and $runRc -gt 0) { Fail $runRc (Get-RunFailText $runRc) }
  Fail 5 ('内核 20 秒内没有连上（127.0.0.1:' + $port + '）。' + "`n`n请查看 kernel\log.txt 与 kernel\kernel2.log；`n或双击「② 关闭Tier7.bat」后重试，仍不行就跑「④ 生成诊断报告.cmd」。")
}

# 管理口（看板）就绪再开浏览器
$adminDeadline = (Get-Date).AddSeconds(8)
while ((Get-Date) -lt $adminDeadline) {
  if (Test-TcpPortOpen -Port $adminPort -TimeoutMs 500) { break }
  Start-Sleep -Milliseconds 400
}

$url = 'http://127.0.0.1:' + $adminPort + '/'
Write-Ok ('内核就绪：' + $url)
try { Start-Process $url } catch {
  if (-not $NoMessageBox) { try { $null = Show-Tier7Message -Text ('内核已启动，但无法自动打开浏览器。请手动访问：' + $url) -Title 'Tier7' } catch { } }
}
exit 0
