<#
  kernel\stop.ps1 —— ② 关闭 Tier7
  ---------------------------------------------------------------------------
  只杀，且仅杀：
    · 本仓库 kernel\node.exe（跑 proxy.js 的那个内核进程）
    · lock.txt 里记录的本仓库守护 PowerShell 进程（kernel\run.ps1）
  绝不碰原版/别人项目里的 node.exe / powershell。

  本机环境（已实测）：
    · 没有 wmic（Win11 24H2 已移除）、tasklist 被拒、Get-CimInstance 被拒
      → 占用者一律用 netstat -ano 解析；
    · Get-Process -Id <pid> 可能因跨会话失败 → 失败就当“不是我们的”，绝不杀。

  用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File kernel\stop.ps1
    powershell ... -File kernel\stop.ps1 -NoPause     # 给 bat 用（bat 自己 pause）
    powershell ... -File kernel\stop.ps1 -DryRun      # 只报告，不动手

  退出码：
    0  已停止（或本来就没在跑）
    1  有目标停不掉 / 端口仍被（可能是外部的）进程占着
#>
param(
  [switch]$NoPause,
  [switch]$DryRun,
  [switch]$Quiet
)

$KernelDir = $PSScriptRoot
$CommonPath = Join-Path $KernelDir 'lib\Common.ps1'
if (-not (Test-Path -LiteralPath $CommonPath)) {
  Write-Host ('[x] 缺少公共库：' + $CommonPath)
  exit 1
}
. $CommonPath

$LockPath = Join-Path $KernelDir 'lock.txt'
$NetStat  = Join-Path $env:SystemRoot 'System32\netstat.exe'
if (-not (Test-Path -LiteralPath $NetStat)) { $NetStat = 'netstat.exe' }

# ---------------------------------------------------------------- 端口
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

function Get-NetstatPortPids {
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
    $id = 0
    if (-not [int]::TryParse([string]$t[$t.Count - 1], [ref]$id)) { continue }
    if ($id -le 0) { continue }
    if ($result -notcontains $id) { $result += $id }
  }
  return $result
}

# ---------------------------------------------------------------- 判定
function ConvertTo-AsciiKey {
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

function Get-ProcessPathSafe {
  param([int]$Id)
  if ($Id -le 0) { return '' }
  $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
  if (-not $p) { return '' }
  try { return [string]$p.Path } catch { return '' }
}

function Get-LockPid {
  if (-not (Test-Path -LiteralPath $LockPath)) { return 0 }
  $id = 0
  try {
    foreach ($ln in @(Get-Content -LiteralPath $LockPath -ErrorAction Stop)) {
      if ($ln -match '^\s*pid\s*=\s*(\d+)') { $id = [int]$Matches[1]; break }
    }
  } catch { return 0 }
  return $id
}

function Stop-Target {
  param([int]$Id, [string]$What)
  if ($Id -le 0) { return $false }
  if ($Id -eq $PID) { return $false }
  if ($DryRun) {
    Write-Info ('[dry] 将结束 ' + $What + '（PID ' + $Id + '）')
    return $true
  }
  try {
    Stop-Process -Id $Id -Force -ErrorAction Stop
    Write-Ok ('已结束 ' + $What + '（PID ' + $Id + '）')
    Write-Tier7Log ('stop: 结束 ' + $What + ' PID ' + $Id) 'info'
    return $true
  } catch {
    Write-Err ('无法结束 ' + $What + '（PID ' + $Id + '）：' + $_.Exception.Message)
    return $false
  }
}

# ---------------------------------------------------------------- 主流程
Write-Step 'Tier7 停止'

$local = Get-Tier7Local
$port = [int]$local.proxyPort
if ($port -le 0) {
  $cfg = Get-Tier7Config
  try { $port = [int]$cfg.proxyPort } catch { $port = 0 }
}
$adminPort = [int]$local.adminPort
if ($adminPort -le 0 -and $port -gt 0) { $adminPort = $port + 1 }

$killedWatch = @()
$killedNode  = @()
$failed      = 0

# 1) 先停守护进程，否则它 5 秒后会把内核又拉起来
$lockPid = Get-LockPid
if ($lockPid -gt 0 -and $lockPid -ne $PID) {
  $p = Get-Process -Id $lockPid -ErrorAction SilentlyContinue
  if ($p) {
    if ($p.ProcessName -match '^(powershell|pwsh)$') {
      # 用启动时间排除 PID 复用（lock.txt 写于守护启动那一刻）
      $ok = $true
      try {
        $written = (Get-Item -LiteralPath $LockPath -ErrorAction Stop).LastWriteTime
        if ($p.StartTime -lt $written.AddSeconds(-60)) { $ok = $false }
      } catch { }
      if ($ok) {
        if (Stop-Target -Id $lockPid -What '守护进程') { $killedWatch += $lockPid } else { $failed = $failed + 1 }
      } else {
        Write-Warn ('lock.txt 里的 PID ' + $lockPid + ' 启动时间对不上（PID 复用），跳过')
      }
    } else {
      Write-Warn ('lock.txt 里的 PID ' + $lockPid + ' 不是 PowerShell 进程，跳过')
    }
  } else {
    Write-Info ('lock.txt 里的 PID ' + $lockPid + ' 已经不在')
  }
}

# 2) 内核 node：只认“路径在本仓库 kernel 下”的 node
if (-not $DryRun) { Start-Sleep -Milliseconds 600 }
$nodeProcs = @()
try { $nodeProcs = @(Get-Process -Name 'node' -ErrorAction SilentlyContinue) } catch { $nodeProcs = @() }

# 2a) 优先用 netstat 找到占端口的 PID，再核路径（最稳）
$portPids = @()
if ($port -gt 0) { $portPids = @(Get-NetstatPortPids -Port $port) }
foreach ($id in $portPids) {
  $nid = [int]$id
  if ($nid -eq $PID) { continue }
  if ($killedNode -contains $nid) { continue }
  $proc = Get-Process -Id $nid -ErrorAction SilentlyContinue
  if (-not $proc) { continue }
  $pth = Get-ProcessPathSafe -Id $nid
  if (-not $pth) { continue }
  if (-not (Test-InRepo $pth)) { continue }
  if (Stop-Target -Id $nid -What ('内核 ' + $proc.ProcessName)) { $killedNode += $nid } else { $failed = $failed + 1 }
}

# 2b) 再扫一遍所有 node（可能监听口没有 / netstat 看不到）
foreach ($p in $nodeProcs) {
  $nid = [int]$p.Id
  if ($nid -eq $PID) { continue }
  if ($killedNode -contains $nid) { continue }
  $pth = Get-ProcessPathSafe -Id $nid
  if (-not $pth) { continue }              # 拿不到路径 → 不是“能确认是我们的”，不杀
  if (-not (Test-InRepo $pth)) { continue }
  if (Stop-Target -Id $nid -What ('内核 ' + $p.ProcessName)) { $killedNode += $nid } else { $failed = $failed + 1 }
}

# 3) 删锁
if (Test-Path -LiteralPath $LockPath) {
  if ($DryRun) {
    Write-Info '[dry] 将删除 lock.txt'
  } else {
    try {
      Remove-Item -LiteralPath $LockPath -Force -ErrorAction Stop
      Write-Info '已删除 lock.txt'
    } catch {
      Write-Warn ('删除 lock.txt 失败：' + $_.Exception.Message)
    }
  }
}

# 4) 校验端口
if (-not $DryRun) { Start-Sleep -Milliseconds 600 }
foreach ($chkPort in @($port, $adminPort)) {
  if ($chkPort -le 0) { continue }
  if (-not (Test-PortHeld -Port $chkPort)) { continue }
  $pids = @(Get-NetstatPortPids -Port $chkPort)
  $who = '未知进程'
  $ours = $false
  if ($pids.Count -gt 0) {
    $hid = [int]$pids[0]
    $hp = Get-Process -Id $hid -ErrorAction SilentlyContinue
    if ($hp) { $who = $hp.ProcessName + '（PID ' + $hid + '）' }
    else { $who = 'PID ' + $hid }
    $hpath = Get-ProcessPathSafe -Id $hid
    if ($hpath) { if (Test-InRepo $hpath) { $ours = $true } }
  }
  if ($ours) {
    Write-Warn ('端口 ' + $chkPort + ' 仍被本仓库进程占用：' + $who)
  } else {
    Write-Warn ('端口 ' + $chkPort + ' 仍被占用：' + $who + '（不是本仓库进程，未处理）')
  }
  $failed = $failed + 1
}

# 5) 收尾
Write-Info ('守护进程 ' + $killedWatch.Count + ' 个；内核 node ' + $killedNode.Count + ' 个')
if ($killedWatch.Count -eq 0 -and $killedNode.Count -eq 0 -and $failed -eq 0) {
  Write-Ok '没有正在运行的 Tier7 进程'
}

if (-not $NoPause -and -not $Quiet) {
  Write-Host ''
  try { Read-Host '按回车键退出' | Out-Null } catch { }
}

if ($failed -gt 0) { exit 1 }
exit 0
